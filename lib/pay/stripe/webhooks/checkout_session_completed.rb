module Pay
  module Stripe
    module Webhooks
      class CheckoutSessionCompleted
        def call(event)
          customer = locate_owner(event.data.object, stripe_account: event.try(:account)) || Pay::Stripe.find_pay_customer(event.data.object.customer)

          # By the time CheckoutSessionCompleted is fired, we probably missed the original events
          # Instead, we can sync the payment intent or subscription during this event to ensure they're in the database

          if (payment_intent_id = event.data.object.payment_intent)
            payment_intent = Pay::Stripe.client(customer: customer).v1.payment_intents.retrieve(payment_intent_id, {}, {stripe_account: event.try(:account)}.compact)
            Pay::Stripe::Charge.sync(payment_intent.latest_charge, stripe_account: event.try(:account), customer: customer) if payment_intent.latest_charge
          end

          if (subscription_id = event.data.object.subscription)
            pay_subscription = Pay::Stripe::Subscription.sync(subscription_id, stripe_account: event.try(:account), customer: customer)
            move_payment_method_to_customer(pay_subscription) if pay_subscription && Pay::Stripe.apply_payment_method_to_subscriptions
          end
        end

        # Stripe Checkout saves the payment method on the subscription. Make it the customer's default instead,
        # so a new default later applies to the subscription too.
        def move_payment_method_to_customer(pay_subscription)
          subscription = pay_subscription.api_record
          return if subscription.collection_method == "send_invoice"
          payment_method_id = subscription.default_payment_method.try(:id) || subscription.default_payment_method
          return unless payment_method_id.to_s.start_with?("pm_")

          pay_subscription.customer.update_default_payment_method(payment_method_id)
          pay_subscription.update_payment_method("")
        rescue Pay::Error => e
          Rails.logger.info "Moving the payment method of #{pay_subscription.processor_id} to its customer failed: #{e.message}"
        end

        # Associates the Stripe customer from the session with the record referenced by client_reference_id
        # and returns its Pay::Customer
        #
        # Sessions in payment or setup mode don't always create a Stripe customer (for example Payment Links with
        # customer_creation: if_required), so skip those rather than clearing an existing processor_id.
        # Also refuse to overwrite an existing different processor_id, since client_reference_id on Payment Links
        # is client-supplied and replacing processor_id would orphan webhooks for the existing Stripe customer
        # (returning nil here lets `call` fall back to `find_pay_customer`).
        def locate_owner(object, stripe_account: nil)
          return if object.client_reference_id.nil? || object.customer.nil?

          owner = Pay::Stripe.find_by_client_reference_id(object.client_reference_id)
          existing = owner&.pay_customers&.active&.find_by(processor: :stripe, stripe_account: stripe_account)

          if existing&.processor_id.blank?
            owner&.add_payment_processor(:stripe, processor_id: object.customer, stripe_account: stripe_account)
          elsif existing.processor_id == object.customer
            existing
          else
            Rails.logger.error "[Pay] Skipping client_reference_id #{object.client_reference_id}: already linked to #{existing.processor_id} (session has #{object.customer})"
            nil
          end
        end
      end
    end
  end
end
