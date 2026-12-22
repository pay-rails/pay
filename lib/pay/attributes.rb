module Pay
  # Adds Pay methods to ActiveRecord models

  module Attributes
    extend ActiveSupport::Concern

    module CustomerExtension
      extend ActiveSupport::Concern

      included do
        class_attribute :pay_default_payment_processor, :pay_stripe_customer_attributes, :pay_braintree_customer_attributes

        has_many :pay_customers, class_name: "Pay::Customer", as: :owner, inverse_of: :owner
        has_many :pay_charges, through: :pay_customers, class_name: "Pay::Charge", source: :charges
        has_many :pay_subscriptions, through: :pay_customers, class_name: "Pay::Subscription", source: :subscriptions
        has_one :payment_processor, -> { where(default: true, deleted_at: nil) }, class_name: "Pay::Customer", as: :owner, inverse_of: :owner

        after_commit :cancel_active_pay_subscriptions!, on: [:destroy]

        Pay::Stripe.model_names << name if Pay::Stripe.enabled?
      end

      # Changes a user's payment processor
      #
      # This has several effects:
      # - Finds or creates a Pay::Customer for the process and marks it as default
      # - Removes the default flag from all other Pay::Customers
      # - Removes the default flag from all Pay::PaymentMethods
      def set_payment_processor(processor_name, allow_fake: false, stripe_account: nil, **attributes)
        klass, processor = Attributes.resolve_processor(processor_name, Pay::Customer, allow_fake: allow_fake)

        with_lock do
          pay_customers.update_all(default: false)
          pay_customer = pay_customers.active.where(
            Pay::Customer.inheritance_column => klass.name,
            :processor => processor,
            :stripe_account => stripe_account
          ).first_or_initialize
          pay_customer.assign_attributes(attributes)
          pay_customer.update!(Pay::Customer.inheritance_column => klass.name, :processor => processor, :default => true)
        end

        # Return new payment processor
        reload_payment_processor
      end

      def add_payment_processor(processor_name, allow_fake: false, stripe_account: nil, **attributes)
        klass, processor = Attributes.resolve_processor(processor_name, Pay::Customer, allow_fake: allow_fake)

        pay_customer = pay_customers.active.where(
          Pay::Customer.inheritance_column => klass.name,
          :processor => processor,
          :stripe_account => stripe_account
        ).first_or_initialize
        pay_customer.assign_attributes(attributes)
        pay_customer.update!(Pay::Customer.inheritance_column => klass.name, :processor => processor)
        pay_customer
      end

      def payment_processor
        current_processor = super

        if current_processor.blank? && self.class.pay_default_payment_processor.present?
          set_payment_processor(self.class.pay_default_payment_processor, allow_fake: true)
        else
          current_processor
        end
      end

      def cancel_active_pay_subscriptions!
        subscriptions = pay_subscriptions.active
        if Pay::Stripe.enabled?
          subscriptions = subscriptions.or(pay_subscriptions.merge(Pay::Stripe::Subscription.cancelable))
        end
        if Pay::Braintree.enabled?
          subscriptions = subscriptions.or(pay_subscriptions.merge(Pay::Braintree::Subscription.cancelable))
        end

        failure = nil
        subscriptions.find_each do |subscription|
          subscription.cancel_after_owner_destroy!
        rescue StandardError, NotImplementedError => error
          # The owner is already gone. Attempt every cancellation before reporting a failure.
          Rails.logger.error "[Pay] Failed to cancel #{subscription.class.name} #{subscription.id}: #{error.message}"
          failure ||= error
        end
        raise failure if failure
      end
    end

    module MerchantExtension
      extend ActiveSupport::Concern

      included do
        has_many :pay_merchants, class_name: "Pay::Merchant", as: :owner, inverse_of: :owner
        has_one :merchant_processor, -> { where(default: true) }, class_name: "Pay::Merchant", as: :owner, inverse_of: :owner
      end

      def set_merchant_processor(processor_name, allow_fake: false, **attributes)
        klass, processor = Attributes.resolve_processor(processor_name, Pay::Merchant, allow_fake: allow_fake)

        with_lock do
          pay_merchants.update_all(default: false)
          pay_merchant = pay_merchants.where(
            Pay::Merchant.inheritance_column => klass.name,
            :processor => processor
          ).first_or_initialize
          pay_merchant.assign_attributes(attributes)
          pay_merchant.update!(Pay::Merchant.inheritance_column => klass.name, :processor => processor, :default => true)
        end

        # Return new payment processor
        reload_merchant_processor
      end
    end

    # Resolves a processor name to its Pay class and canonical name, e.g. "Stripe" => [Pay::Stripe::Customer, "stripe"].
    # Checks the resolved class, not the name, because names like "FakeProcessor" also classify to the fake processor.
    def self.resolve_processor(processor_name, base_class, allow_fake:)
      model = base_class.name.demodulize
      klass = "Pay::#{processor_name.to_s.classify}::#{model}".constantize
      raise ArgumentError, "not a valid payment processor" unless klass < base_class
      raise Pay::Error, "Processor `#{processor_name}` is not allowed" if klass <= Pay::FakeProcessor.const_get(model) && !allow_fake

      [klass, klass.name.deconstantize.demodulize.underscore]
    end

    class_methods do
      def pay_customer(options = {})
        include Billable::SyncCustomer
        include CustomerExtension

        self.pay_default_payment_processor = options[:default_payment_processor]
        self.pay_stripe_customer_attributes = options[:stripe_attributes]
        self.pay_braintree_customer_attributes = options[:braintree_attributes]
      end

      def pay_merchant(options = {})
        include MerchantExtension
      end
    end
  end
end
