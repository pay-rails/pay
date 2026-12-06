module Pay
  module Stripe
    module Webhooks
      class CustomerUpdated
        def call(event)
          object = event.data.object
          pay_customer = Pay::Stripe.find_pay_customer(object.id)

          # Couldn't find user, we can skip
          return unless pay_customer.present?

          stripe_customer = pay_customer.api_record

          attributes = {
            object: stripe_customer.to_hash
          }

          # Sync invoice credit balance and currency
          if stripe_customer.invoice_credit_balance.present?
            attributes[:invoice_credit_balance] = stripe_customer.invoice_credit_balance
            attributes[:currency] = stripe_customer.currency
          end

          pay_customer.update(attributes)

          # Sync default card
          if (payment_method_id = stripe_customer.invoice_settings.default_payment_method)
            Pay::Stripe::PaymentMethod.sync(payment_method_id, stripe_account: event.try(:account), customer: pay_customer, default: true)
            if default_payment_method_changed?(event)
              move_subscriptions_to_default_payment_method(pay_customer) if Pay::Stripe.apply_payment_method_to_subscriptions
              retry_open_invoices(pay_customer)
            end
          else
            # No default payment method set
            pay_customer.payment_methods.update_all(default: false)
          end
        end

        private

        def default_payment_method_changed?(event)
          event.data.previous_attributes.to_hash[:invoice_settings]&.key?(:default_payment_method)
        end

        # Clears the payment method set on each subscription so they all charge the customer's default.
        # Subscriptions paid by sending invoices aren't charged automatically, so they're left alone.
        def move_subscriptions_to_default_payment_method(pay_customer)
          subscriptions = pay_customer.subscriptions.where.not(status: %w[canceled incomplete incomplete_expired]).where.not(payment_method_id: nil)
          subscriptions.each do |subscription|
            next if send_invoice?(subscription)
            subscription.update_payment_method("")
          rescue Pay::Error => e
            Rails.logger.info "Moving #{subscription.processor_id} to the default payment method failed: #{e.message}"
          end
        end

        # Retry past due invoices as soon as a new default payment method is set,
        # instead of waiting for Stripe's next scheduled retry.
        # Subscriptions with their own payment method don't use the customer's default, so they're skipped.
        def retry_open_invoices(pay_customer)
          pay_customer.subscriptions.where(status: :past_due, payment_method_id: nil).each do |subscription|
            next if send_invoice?(subscription)
            subscription.pay_open_invoices
          rescue Pay::Error => e
            Rails.logger.info "Retrying open invoices for #{subscription.processor_id} failed: #{e.message}"
          end
        end

        def send_invoice?(subscription)
          subscription.object&.dig("collection_method") == "send_invoice"
        end
      end
    end
  end
end
