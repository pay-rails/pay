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
            Pay::Stripe::PaymentMethod.sync(payment_method_id, stripe_account: event.try(:account), customer: pay_customer)
            retry_open_invoices(pay_customer) if default_payment_method_changed?(event)
          else
            # No default payment method set
            pay_customer.payment_methods.update_all(default: false)
          end
        end

        private

        def default_payment_method_changed?(event)
          event.data.previous_attributes.to_hash[:invoice_settings]&.key?(:default_payment_method)
        end

        # Retry past due invoices as soon as a new default payment method is set,
        # instead of waiting for Stripe's next scheduled retry.
        # Subscriptions with their own payment method don't use the customer's default, so they're skipped.
        def retry_open_invoices(pay_customer)
          client = Pay::Stripe.client(customer: pay_customer)
          pay_customer.subscriptions.where(status: :past_due, payment_method_id: nil).each do |subscription|
            stripe_options = {stripe_account: subscription.stripe_account || pay_customer.stripe_account}.compact
            client.v1.invoices.list({subscription: subscription.processor_id, status: :open}, stripe_options).auto_paging_each do |invoice|
              client.v1.invoices.pay(invoice.id, {off_session: true}, stripe_options)
            rescue ::Stripe::StripeError => e
              Rails.logger.info "Retrying open invoice #{invoice.id} for #{subscription.processor_id} failed: #{e.message}"
            end
          rescue ::Stripe::StripeError => e
            Rails.logger.info "Retrying open invoices for #{subscription.processor_id} failed: #{e.message}"
          end
        end
      end
    end
  end
end
