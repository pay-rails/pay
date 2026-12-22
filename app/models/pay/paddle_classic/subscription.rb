module Pay
  module PaddleClassic
    class Subscription < Pay::Subscription
      extend Pay::Sync

      store_accessor :data, :paddle_update_url
      store_accessor :data, :paddle_cancel_url

      TERMINAL_STATUSES = Pay.make_shareable(%w[canceled deleted])

      # Paddle can resume a paused subscription or retry a past due payment after access has stopped.
      # Canceling only leaves a subscription active until ends_at. With any other status, a past ends_at
      # is left over from a sync or webhook and the subscription is still running in Paddle.
      scope :cancelable, -> { where.not(status: ["active", *TERMINAL_STATUSES]).or(not_ended.where(status: "active")) }

      def cancel_on_destroy?
        (status == "active") ? !ended? : !TERMINAL_STATUSES.include?(status)
      end

      def self.sync(subscription_id, object: nil, name: Pay.default_product_name)
        sync_with_retries do
          subscription = object || PaddleClassic.client.users.list(subscription_id: subscription_id).data.first
          pay_customer = find_pay_customer(subscription.user_id)

          # If passthrough exists (only on webhooks) we can use it to create the Pay::Customer
          if pay_customer.nil? && subscription.passthrough
            owner = Pay::PaddleClassic.owner_from_passthrough(subscription.passthrough)
            pay_customer = owner&.set_payment_processor(:paddle_classic, processor_id: subscription.user_id)
          end

          return unless pay_customer

          attributes = {
            paddle_cancel_url: subscription.cancel_url,
            paddle_update_url: subscription.update_url,
            processor_plan: subscription.plan_id || subscription.subscription_plan_id,
            quantity: subscription.quantity || 1,
            status: subscription.state || subscription.status
          }

          case attributes[:status]
          when "trialing"
            attributes[:trial_ends_at] = Time.zone.parse(subscription.next_bill_date)
            attributes[:ends_at] = nil
          when "active", "past_due"
            attributes[:trial_ends_at] = nil
            attributes[:ends_at] = nil
          when "paused", "deleted"
            # If paused or delete while on trial, set ends_at to match
            attributes[:trial_ends_at] = nil
            attributes[:ends_at] = Time.zone.parse(subscription.next_bill_date)
          end

          # Update or create the subscription
          if (pay_subscription = pay_customer.subscriptions.find_by(processor_id: subscription.subscription_id))
            pay_subscription.with_lock do
              pay_subscription.update!(attributes)
            end
            pay_subscription
          else
            pay_customer.subscriptions.create!(attributes.merge(name: name, processor_id: subscription.subscription_id))
          end
        end
      end

      def api_record(**options)
        PaddleClassic.client.users.list(subscription_id: processor_id).data.try(:first)
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      # Paddle subscriptions are canceled immediately, however we still want to give the user access to the end of the period they paid for
      def cancel(**options)
        return if canceled_in_paddle?

        ends_at = if on_trial?
          trial_ends_at
        elsif paused?
          # Only `pause` sets pause_starts_at. Syncs set ends_at instead, and webhooks may set neither.
          pause_starts_at || self.ends_at || Time.current
        else
          # Paddle reports a scheduled pause as active without a next payment
          record = api_record
          record.next_payment ? Time.parse(record.next_payment.date) : Time.zone.parse(record.paused_from)
        end

        PaddleClassic.client.users.cancel(subscription_id: processor_id)
        update(
          status: (ends_at.future? ? :active : :canceled),
          ends_at: ends_at
        )

        # Remove payment methods since customer cannot be reused after cancelling
        Pay::PaymentMethod.where(customer_id: customer_id).destroy_all
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      def cancel_now!(**options)
        already_canceled = canceled_in_paddle?
        return if ended? && already_canceled

        PaddleClassic.client.users.cancel(subscription_id: processor_id) unless already_canceled
        update(status: :canceled, ends_at: Time.current)

        # Remove payment methods since customer cannot be reused after cancelling
        Pay::PaymentMethod.where(customer_id: customer_id).destroy_all
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      def change_quantity(quantity, **options)
        raise Pay::NotSupportedError, "Paddle does not support setting quantity on subscriptions"
      end

      # A subscription could be set to cancel or pause in the future
      # It is considered on grace period until the cancel or pause time begins
      def on_grace_period?
        (canceled? && Time.current < ends_at) || (paused? && pause_starts_at? && Time.current < pause_starts_at)
      end

      def paused?
        status == "paused"
      end

      def pause
        response = PaddleClassic.client.users.pause(subscription_id: processor_id)
        update(status: :paused, pause_starts_at: Time.zone.parse(response.dig(:next_payment, :date)))
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      def resumable?
        paused?
      end

      def resume
        unless resumable?
          raise Error, "You can only resume paused subscriptions."
        end

        PaddleClassic.client.users.unpause(subscription_id: processor_id)
        update(ends_at: nil, status: :active, pause_starts_at: nil)
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      def swap(plan, **options)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)

        attributes = {plan_id: plan, prorate: options.fetch(:prorate) { true }}
        attributes[:quantity] = quantity if quantity?
        PaddleClassic.client.users.update(subscription_id: processor_id, **attributes)

        update(processor_plan: plan, ends_at: nil, status: :active)
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      private

      # `cancel` sets ends_at for the grace period, but webhooks and syncs also leave it on subscriptions
      # that are still running in Paddle, so ends_at alone doesn't mean it was canceled there.
      def canceled_in_paddle?
        TERMINAL_STATUSES.include?(status) || (canceled? && [nil, "deleted"].include?(api_record&.state))
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_paddle_classic_subscription, Pay::PaddleClassic::Subscription
