module Pay
  module Stripe
    class PaymentMethod < Pay::PaymentMethod
      extend Pay::Sync

      # Syncs a PaymentIntent's payment method to the database
      def self.sync_payment_intent(id, stripe_account: nil, customer: nil)
        payment_intent = Pay::Stripe.client(customer: customer).v1.payment_intents.retrieve(id, {expand: ["payment_method"]}, {stripe_account: stripe_account}.compact)
        payment_method = payment_intent.payment_method
        return unless payment_method
        Pay::Stripe::PaymentMethod.sync(payment_method.id, object: payment_method, stripe_account: stripe_account, customer: customer)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Syncs a SetupIntent's payment method to the database
      def self.sync_setup_intent(id, stripe_account: nil, customer: nil)
        setup_intent = Pay::Stripe.client(customer: customer).v1.setup_intents.retrieve(id, {expand: ["payment_method"]}, {stripe_account: stripe_account}.compact)
        payment_method = setup_intent.payment_method
        return unless payment_method
        Pay::Stripe::PaymentMethod.sync(payment_method.id, object: payment_method, stripe_account: stripe_account, customer: customer)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Syncs PaymentMethod objects from Stripe
      def self.sync(id, object: nil, stripe_account: nil, customer: nil, default: nil, retries: 1)
        sync_with_retries(retries: retries) do
          payment_method = object || Pay::Stripe.client(customer: customer).v1.payment_methods.retrieve(id, {}, {stripe_account: stripe_account}.compact)
          return unless (pay_customer = find_pay_customer(payment_method.customer, customer: customer))
          stripe_account ||= pay_customer.stripe_account

          default = (id == pay_customer.api_record.invoice_settings&.default_payment_method) if default.nil?

          pay_customer.save_payment_method(payment_method, default: default, stripe_account: stripe_account)
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Extracts payment method details from a Stripe::PaymentMethod object
      def self.extract_attributes(payment_method)
        details = payment_method.try(payment_method.type)

        {
          payment_method_type: payment_method.type,
          email: details.try(:email), # Link
          brand: details.try(:brand)&.capitalize,
          last4: details.try(:last4).to_s,
          exp_month: details.try(:exp_month).to_s,
          exp_year: details.try(:exp_year).to_s,
          bank: details.try(:bank_name) || details.try(:bank) # eps, fpx, ideal, p24, acss_debit, etc
        }
      end

      # Sets payment method as default
      def make_default!
        # A different card may have become the default since we loaded this one.
        return if default? && customer.payment_methods.exists?(id: id, default: true)

        customer.update_default_payment_method(processor_id)

        transaction do
          customer.payment_methods.where(default: true).update_all(default: false)
          default_will_change! if default?
          update!(default: true)
        end
        customer.reset_default_payment_method
        true
      end

      # Remove payment method
      def detach
        stripe_client.v1.payment_methods.detach(processor_id, {}, stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      private

      def stripe_client
        Pay::Stripe.client(customer: customer)
      end

      def stripe_options
        {stripe_account: customer.stripe_account}.compact
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_stripe_payment_method, Pay::Stripe::PaymentMethod
