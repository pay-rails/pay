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

          if subscription.items&.first
            item = subscription.items.first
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
            pay_subscription.with_lock { pay_subscription.update!(attributes) }
            pay_subscription
          else
            create!(attributes.merge(customer: pay_customer, name: name, processor_id: subscription_id))
          end
        end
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

        remove_scheduled_pause if will_pause?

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

      def change_quantity(quantity, **options)
        items = [{
          price_id: processor_plan,
          quantity: quantity
        }]

        ::Paddle::Subscription.update(
          id: processor_id,
          items: items,
          proration_billing_mode: options.delete(:proration_billing_mode) || "prorated_immediately"
        )
        update(quantity: quantity)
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
        paused?
      end

      def resume
        unless resumable?
          raise Error, "You can only resume paused subscriptions."
        end

        # Paddle Billing API only allows "resuming" subscriptions when they are paused
        if will_pause?
          remove_scheduled_pause
        else
          ::Paddle::Subscription.resume(id: processor_id, effective_from: "immediately")
        end

        update(ends_at: nil, status: :active, pause_starts_at: nil, pause_resumes_at: nil)
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      def swap(plan, **options)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)

        items = [{
          price_id: plan,
          quantity: quantity || 1
        }]

        ::Paddle::Subscription.update(
          id: processor_id,
          items: items,
          proration_billing_mode: options.delete(:proration_billing_mode) || "prorated_immediately"
        )
        update(processor_plan: plan, ends_at: nil, status: :active)
      rescue ::Paddle::ErrorGenerator => e
        raise Pay::PaddleBilling::Error, e
      end

      private

      # Paddle rejects changes to a subscription with a scheduled change
      def remove_scheduled_pause
        ::Paddle::Subscription.update(id: processor_id, scheduled_change: nil)
        update!(pause_starts_at: nil, pause_resumes_at: nil)
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_paddle_billing_subscription, Pay::PaddleBilling::Subscription
