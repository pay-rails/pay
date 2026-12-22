module Pay
  module Braintree
    class Subscription < Pay::Subscription
      extend Pay::Sync

      TERMINAL_STATUSES = Pay.make_shareable(%w[canceled expired])

      # Braintree can still bill past due and pending subscriptions
      scope :cancelable, -> { not_ended.where.not(status: TERMINAL_STATUSES) }

      def cancel_on_destroy?
        !ended? && !TERMINAL_STATUSES.include?(status)
      end

      def self.sync(subscription_id, object: nil, name: nil)
        sync_with_retries do
          subscription = object || Pay.braintree_gateway.subscription.find(subscription_id)

          # The customer is only reachable through the subscription's payment method
          payment_method = Pay.braintree_gateway.payment_method.find(subscription.payment_method_token)
          return unless (pay_customer = find_pay_customer(payment_method.customer_id))

          # Sync the PaymentMethod since we've got it
          pay_customer.save_payment_method(payment_method, default: payment_method.default?)

          attributes = {
            created_at: subscription.created_at,
            current_period_end: subscription.billing_period_end_date,
            current_period_start: subscription.billing_period_start_date,
            payment_method_id: subscription.payment_method_token,
            processor_plan: subscription.plan_id,
            status: subscription.status.parameterize(separator: "_"),
            trial_ends_at: (subscription.created_at + subscription.trial_duration.send(subscription.trial_duration_unit) if subscription.trial_period)
          }

          # Canceled subscriptions should have access through the paid_through_date or updated_at
          if subscription.status == "Canceled"
            attributes[:ends_at] = subscription.updated_at

          # Set grace period for subscriptions that are marked to be canceled
          elsif subscription.status == "Active" && subscription.number_of_billing_cycles
            attributes[:ends_at] = subscription.paid_through_date.end_of_day
          end

          if (pay_subscription = find_by(customer: pay_customer, processor_id: subscription.id))
            pay_subscription.with_lock { pay_subscription.update!(attributes) }
          else
            name ||= Pay.default_product_name
            create!(attributes.merge(customer: pay_customer, name: name, processor_id: subscription.id))
          end
        end
      end

      def api_record(**options)
        gateway.subscription.find(processor_id)
      end

      def cancel(**options)
        return if canceled?

        # Braintree doesn't allow canceling at period end while on trial, so trials are canceled immediately
        result = if on_trial?
          gateway.subscription.cancel(processor_id)
        else
          gateway.subscription.update(processor_id, {number_of_billing_cycles: api_record.current_billing_cycle})
        end
        sync_cancellation!(result)
      rescue ::Braintree::BraintreeError => e
        raise Pay::Braintree::Error, e
      end

      def cancel_now!(**options)
        return if canceled? && ends_at.past?

        result = gateway.subscription.cancel(processor_id)
        sync_cancellation!(result)
      rescue ::Braintree::BraintreeError => e
        raise Pay::Braintree::Error, e
      end

      def change_quantity(quantity, **options)
        raise Pay::NotSupportedError, "Braintree does not support setting quantity on subscriptions"
      end

      def paused?
        false
      end

      def pause
        raise Pay::NotSupportedError, "Braintree does not support pausing subscriptions"
      end

      def resumable?
        on_grace_period?
      end

      def resume
        unless resumable?
          raise Error, "You can only resume subscriptions within their grace period."
        end

        if canceled? && on_trial?
          duration = trial_ends_at.to_date - Date.today

          customer.subscribe(
            name: name,
            plan: processor_plan,
            trial_period: true,
            trial_duration: duration.to_i,
            trial_duration_unit: :day
          )
        else
          gateway.subscription.update(processor_id, {
            never_expires: true,
            number_of_billing_cycles: nil
          })
        end

        update(ends_at: nil, status: :active)
      rescue ::Braintree::BraintreeError => e
        raise Pay::Braintree::Error, e
      end

      def swap(plan, **options)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)

        if on_grace_period? && processor_plan == plan
          resume
          return
        end

        unless active?
          customer.subscribe(name: name, plan: plan, trial_period: false)
          return
        end

        braintree_plan = find_braintree_plan(plan)
        prorate = options.fetch(:prorate) { true }

        if would_change_billing_frequency?(braintree_plan) && prorate
          swap_across_frequencies(braintree_plan)
          return
        end

        result = gateway.subscription.update(processor_id, {
          plan_id: braintree_plan.id,
          price: braintree_plan.price,
          never_expires: true,
          number_of_billing_cycles: nil,
          options: {
            prorate_charges: prorate
          }
        })
        raise Error, "Braintree failed to swap plans: #{result.message}" unless result.success?

        update(processor_plan: plan, ends_at: nil, status: :active)
      rescue ::Braintree::BraintreeError => e
        raise Pay::Braintree::Error, e
      end

      # Retries the latest invoice for a Past Due subscription
      def retry_failed_payment
        result = gateway.subscription.retry_charge(
          processor_id,
          nil, # amount if different
          true # submit for settlement
        )

        if result.success?
          update(status: :active)
        end
      end

      private

      def gateway
        Pay.braintree_gateway
      end

      # Braintree rejects canceling a subscription that has already ended there.
      # Syncing first records that, so only raise if the subscription is still running.
      def sync_cancellation!(result)
        sync!(object: result.subscription)
        raise Pay::Braintree::Error, result unless result.success? || TERMINAL_STATUSES.include?(status)
      end

      def would_change_billing_frequency?(plan)
        plan.billing_frequency != find_braintree_plan(processor_plan).billing_frequency
      end

      def find_braintree_plan(id)
        @braintree_plans ||= gateway.plan.all
        @braintree_plans.find { |p| p.id == id }
      end

      # Helper methods for swapping plans
      def switching_to_monthly_plan?(current_plan, plan)
        current_plan.billing_frequency == 12 && plan.billing_frequency == 1
      end

      def discount_for_switching_to_monthly(current_plan, plan)
        cycles = (money_remaining_on_yearly_plan(current_plan) / plan.price).floor
        ActiveSupport::InheritableOptions.new(
          amount: plan.price,
          number_of_billing_cycles: cycles
        )
      end

      def money_remaining_on_yearly_plan(current_plan)
        end_date = api_record.billing_period_end_date.to_date
        (current_plan.price / 365) * (end_date - Date.today)
      end

      def discount_for_switching_to_yearly(amount: 0)
        api_record.discounts.each do |discount|
          if discount.id == "plan-credit"
            amount += discount.amount * discount.number_of_billing_cycles
          end
        end

        ActiveSupport::InheritableOptions.new(amount: amount, number_of_billing_cycles: 1)
      end

      def swap_across_frequencies(plan)
        current_plan = find_braintree_plan(processor_plan)

        discount = if switching_to_monthly_plan?(current_plan, plan)
          discount_for_switching_to_monthly(current_plan, plan)
        else
          discount_for_switching_to_yearly
        end

        options = {}

        if discount.amount > 0 && discount.number_of_billing_cycles > 0
          options = {
            discounts: {
              add: [
                {
                  inherited_from_id: "plan-credit",
                  amount: discount.amount.round(2),
                  number_of_billing_cycles: discount.number_of_billing_cycles
                }
              ]
            }
          }
        end

        # If subscribe fails we will raise a Pay::Braintree::Error and not cancel the current subscription
        customer.subscribe(**options.merge(name: name, plan: plan.id))

        cancel_now!
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_braintree_subscription, Pay::Braintree::Subscription
