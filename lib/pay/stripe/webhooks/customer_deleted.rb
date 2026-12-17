module Pay
  module Stripe
    module Webhooks
      class CustomerDeleted
        def call(event)
          object = event.data.object
          pay_customer = Pay::Stripe.find_pay_customer(object.id)

          # Skip processing if this customer is not in the database
          return unless pay_customer

          # Stripe has already canceled the customer's subscriptions, including paused ones.
          pay_customer.subscriptions.cancelable.update_all(ends_at: Time.current, status: "canceled")

          # Remove all payment methods
          pay_customer.payment_methods.destroy_all

          # Mark customer as deleted
          pay_customer.update!(default: false, deleted_at: Time.current)
        end
      end
    end
  end
end
