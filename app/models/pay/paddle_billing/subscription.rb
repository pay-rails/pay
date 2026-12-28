module Pay
  module PaddleBilling
    class Subscription < Pay::Subscription
      extend Pay::Sync

      store_accessor :data, :paddle_update_url
      store_accessor :data, :paddle_cancel_url

      # Paddle can resume a paused subscription or retry a past due payment after access has stopped.
      scope :cancelable, -> { not_ended.where.not(status: "canceled") }

      def cancel_on_destroy?
        !ended? && status != "canceled"
      end

      def self.sync_from_transaction(transaction_id)
        Pay.deprecator.warn "Pay::PaddleBilling::Subscription.sync_from_transaction is deprecated, use Pay::PaddleBilling.sync_transaction instead"
        Pay::PaddleBilling.sync_transaction(transaction_id)
      end

      def self.sync(subscription_id, object: nil, name: Pay.default_product_name)
        sync_with_retries do
          subscription = object || ::Paddle::Subscription.retrieve(id: subscription_id)
          return unless (pay_customer = find_pay_customer(subscription.customer_id))

          # Webhooks can arrive late or out of order. If the stored plan isn't in this one, or is a marked add-on,
          # read the current items from Paddle so an old event can't store the wrong plan
          if object && (plan = where(customer: pay_customer, processor_id: subscription_id).pick(:processor_plan)) && without_add_ons(subscription.items.to_a).none? { |entry| entry.price.id == plan }
            subscription = ::Paddle::Subscription.retrieve(id: subscription_id)
          end

          attributes = {
            current_period_end: subscription.current_billing_period&.ends_at,
            current_period_start: subscription.current_billing_period&.starts_at,
            ends_at: (subscription.canceled_at ? Time.parse(subscription.canceled_at) : nil),
            metadata: subscription.custom_data,
            paddle_cancel_url: subscription.management_urls&.cancel,
            paddle_update_url: subscription.management_urls&.update_payment_method,
            pause_resumes_at: nil,
            pause_starts_at: (subscription.paused_at ? Time.parse(subscription.paused_at) : nil),
            status: subscription.status
          }

          plan_items = without_add_ons(subscription.items.to_a)
          if (item = plan_items.first)
            attributes[:processor_plan] = item.price.id
            attributes[:quantity] = item.quantity
          end

          case attributes[:status]
          when "canceled"
            attributes[:pause_starts_at] = nil
            # Remove payment methods since customer cannot be reused after cancelling
            pay_customer.payment_methods.destroy_all
          when "trialing"
            attributes[:trial_ends_at] = Time.parse(subscription.next_billed_at) if subscription.next_billed_at
          when "active", "past_due"
            attributes[:trial_ends_at] = nil
            attributes[:pause_starts_at] = nil
            attributes[:ends_at] = nil
          end

          case subscription.scheduled_change&.action
          when "cancel"
            attributes[:ends_at] = Time.parse(subscription.scheduled_change.effective_at)
          when "pause"
            attributes[:pause_starts_at] = Time.parse(subscription.scheduled_change.effective_at)
            attributes[:pause_resumes_at] = Time.parse(subscription.scheduled_change.resume_at) if subscription.scheduled_change.resume_at
          when "resume"
            attributes[:pause_resumes_at] = Time.parse(subscription.scheduled_change.effective_at)
          end

          # Update or create the subscription
          if (pay_subscription = find_by(customer: pay_customer, processor_id: subscription_id))
            pay_subscription.with_lock do
              # Paddle doesn't promise an order for items, so the first one may be an unmarked add-on. Keep following the current plan
              if (plan_item = plan_items.find { |entry| entry.price.id == pay_subscription.processor_plan })
                attributes[:processor_plan] = plan_item.price.id
                attributes[:quantity] = plan_item.quantity
              end
              pay_subscription.update!(attributes)
            end
            pay_subscription
          else
            create!(attributes.merge(customer: pay_customer, name: name, processor_id: subscription_id))
          end
        end
      end

      # Paddle has no field that tells add-ons from plans, so apps mark add-on prices with pay_addon in their custom data.
      # A subscription still needs a plan, so when every item is marked they're all returned
      def self.without_add_ons(items)
        items.reject { |item| item.price.custom_data&.pay_addon.to_s == "true" }.presence || items
      end

      def api_record(**options)
        @api_record ||= ::Paddle::Subscription.retrieve(id: processor_id, **options)
      end

      # Get a transaction to update payment method
      def payment_method_transaction
        ::Paddle::Subscription.get_transaction(id: processor_id)
      end

      # If a subscription is paused, cancel immediately
      # Otherwise, cancel at period end. A scheduled pause is removed first
      # Canceling immediately replaces a cancellation that is already scheduled
      def cancel(**options)
        return if ended? || (canceled? && options[:effective_from] != "immediately")

        remove_scheduled_change if will_pause?

        response = ::Paddle::Subscription.cancel(
          id: processor_id,
          effective_from: options.fetch(:effective_from, paused? ? "immediately" : "next_billing_period")
        )
        self.pause_starts_at = self.pause_resumes_at = nil if response.status == "canceled"
        update(
          status: response.status,
          ends_at: response.scheduled_change&.effective_at || Time.current
        )
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      def cancel_now!(**options)
        cancel(**options.merge(effective_from: "immediately"))
      end

      # Changes the quantity of the plan's item. Other items on the subscription are kept
      def change_quantity(quantity, **options)
        items, plan_item = current_items
        plan = plan_item.price.id

        @api_record = ::Paddle::Subscription.update(
          id: processor_id,
          items: replace_plan_item(items, plan_item, plan: plan, quantity: quantity),
          proration_billing_mode: options.delete(:proration_billing_mode) || "prorated_immediately"
        )
        update(processor_plan: plan, quantity: quantity)
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      # A subscription could be set to cancel or pause in the future
      # It is considered on grace period until the cancel or pause time begins
      def on_grace_period?
        (canceled? && ends_at.future?) || will_pause?
      end

      def will_pause?
        pause_starts_at? && pause_starts_at.future?
      end

      # Paddle keeps the status `active` until a scheduled pause starts, so check pause_starts_at as well
      def paused?
        status == "paused" || pause_starts_at?
      end

      # Pauses the subscription at the end of the current billing period
      def pause
        response = ::Paddle::Subscription.pause(id: processor_id)
        update!(
          status: response.status,
          pause_starts_at: response.scheduled_change.effective_at,
          pause_resumes_at: response.scheduled_change.resume_at
        )
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      def resumable?
        on_grace_period? || paused?
      end

      # Resumes a subscription that is paused, or that is set to cancel or pause in the future
      def resume
        unless resumable?
          raise Error, "You can only resume subscriptions that are paused or within their grace period."
        end

        # A scheduled cancel or pause hasn't changed the status yet, so a trial stays a trial
        remove_scheduled_change if on_grace_period?

        # Paddle Billing API only allows "resuming" subscriptions when they are paused
        if paused?
          ::Paddle::Subscription.resume(id: processor_id, effective_from: "immediately")
          update(ends_at: nil, status: :active, pause_starts_at: nil, pause_resumes_at: nil)
        end

        true
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      # Replaces the plan's item. Other items on the subscription are kept
      #
      # Pass the complete list of items to change or remove add-ons at the same time:
      # swap("pri_yearly", items: [{price_id: "pri_yearly", quantity: 1}])
      def swap(plan, **options)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)

        if (items = options.delete(:items)&.map(&:symbolize_keys))
          raise ArgumentError, "items must include #{plan}" unless items.any? { |item| item[:price_id] == plan }
        else
          items, plan_item = current_items
          items = replace_plan_item(items, plan_item, plan: plan, quantity: plan_item.quantity)
        end

        @api_record = ::Paddle::Subscription.update(
          id: processor_id,
          items: items,
          proration_billing_mode: options.delete(:proration_billing_mode) || "prorated_immediately"
        )

        # The webhook for this change may have been processed first and stored an add-on's quantity, so always write it
        quantity_will_change!
        new_quantity = items.find { |item| item[:price_id] == plan }[:quantity] || quantity
        update(processor_plan: plan, quantity: new_quantity, ends_at: nil, status: :active)
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      private

      # The subscription's items in Paddle and the one that is the plan
      def current_items
        # Only recurring items can be sent
        items = ::Paddle::Subscription.retrieve(id: processor_id).items.to_a.reject { |item| item.recurring == false }
        plan_items = self.class.without_add_ons(items)
        plan_item = plan_items.find { |item| item.price.id == processor_plan } || (plan_items.first if plan_items.one?)
        raise Error, "Couldn't find #{processor_plan} in the subscription's items. Sync the subscription and try again." unless plan_item

        [items, plan_item]
      end

      # Paddle replaces the whole list of items on update and removes the ones left out, so send the others back
      def replace_plan_item(items, plan_item, plan:, quantity:)
        items.filter_map do |item|
          if item.equal?(plan_item)
            {price_id: plan, quantity: quantity}
          elsif item.price.id != plan # Paddle rejects duplicate prices, so an add-on that becomes the plan is replaced by it
            {price_id: item.price.id, quantity: item.quantity}
          end
        end
      end

      # Paddle rejects changes to a subscription with a scheduled change
      def remove_scheduled_change
        response = ::Paddle::Subscription.update(id: processor_id, scheduled_change: nil)
        update!(status: response.status, ends_at: nil, pause_starts_at: nil, pause_resumes_at: nil)
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_paddle_billing_subscription, Pay::PaddleBilling::Subscription
