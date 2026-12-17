module Pay
  module Stripe
    class Customer < Pay::Customer
      include Pay::Routing

      has_many :charges, dependent: :destroy, class_name: "Pay::Stripe::Charge"
      has_many :subscriptions, dependent: :destroy, class_name: "Pay::Stripe::Subscription"
      has_many :payment_methods, dependent: :destroy, class_name: "Pay::Stripe::PaymentMethod"
      has_one :default_payment_method, -> { where(default: true) }, class_name: "Pay::Stripe::PaymentMethod", inverse_of: :customer

      # Returns a hash of attributes for the Stripe::Customer object
      def api_record_attributes
        attributes = case owner.class.pay_stripe_customer_attributes
        when Symbol
          owner.send(owner.class.pay_stripe_customer_attributes, self)
        when Proc
          owner.class.pay_stripe_customer_attributes.call(self)
        end

        # Guard against attributes being returned nil
        attributes ||= {}

        {email: email, name: customer_name}.merge(attributes)
      end

      def api_record(expand: ["tax", "invoice_credit_balance"])
        if processor_id?
          stripe_client.v1.customers.retrieve(processor_id, {expand: expand}, stripe_options)
        else
          created = with_lock do
            unless processor_id?
              stripe_client.v1.customers.create(api_record_attributes.merge(expand: expand), stripe_options).tap do |customer|
                update!(processor_id: customer.id)
              end
            end
          end
          created || api_record(expand: expand)
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def update_api_record(**attributes)
        stripe_client.v1.customers.update(stripe_customer_id, api_record_attributes.merge(attributes), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Charges an amount to the customer's default payment method
      def charge(amount, options = {})
        args = {confirm: true}.merge(options)
        unless args.key?(:payment_method) || args.key?("payment_method")
          args[:payment_method] = reload_default_payment_method&.processor_id
        end
        args[:expand] = Array(args.delete("expand") || args[:expand]) | Pay::Stripe::Charge::PAYMENT_INTENT_EXPAND
        payment_intent = create_payment_intent(amount, args)

        Pay::Payment.new(payment_intent, stripe_account: stripe_account).validate

        charge = payment_intent.latest_charge
        raise Pay::Stripe::Error, "PaymentIntent #{payment_intent.id} has no latest charge" unless charge

        if charge.is_a?(String)
          Pay::Stripe::Charge.sync(charge, stripe_account: stripe_account, customer: self)
        else
          Pay::Stripe::Charge.sync(charge.id, object: charge, stripe_account: stripe_account, customer: self)
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def subscribe(name: Pay.default_product_name, plan: Pay.default_plan_name, **options)
        quantity = options.delete(:quantity)
        opts = {
          items: [price: plan, quantity: quantity]
        }.merge(options)

        # Load the Stripe customer to verify it exists and update payment method if needed
        opts[:customer] = stripe_customer_id

        # Create subscription on Stripe
        stripe_sub = stripe_client.v1.subscriptions.create(Pay::Stripe::Subscription.expand_options(opts), stripe_options)

        # Save Pay::Subscription
        subscription = Pay::Stripe::Subscription.sync(stripe_sub.id, object: stripe_sub, name: name, customer: self)

        # No trial, payment method requires SCA
        if options[:payment_behavior].to_s != "default_incomplete" && subscription.incomplete?
          payment_intent_id = stripe_sub.latest_invoice.payments.first.payment.payment_intent
          Pay::Payment.from_id(payment_intent_id, stripe_account: stripe_account, customer: self).validate
        end

        subscription
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def add_payment_method(payment_method_id, default: false)
        payment_method = stripe_client.v1.payment_methods.attach(payment_method_id, {customer: stripe_customer_id}, stripe_options)

        update_default_payment_method(payment_method.id) if default

        save_payment_method(payment_method, default: default)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Makes a payment method already attached to the customer their default for invoices
      def update_default_payment_method(payment_method_id)
        stripe_client.v1.customers.update(stripe_customer_id, {invoice_settings: {default_payment_method: payment_method_id}}, stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Save the Stripe::PaymentMethod to the database
      def save_payment_method(payment_method, default:, stripe_account: self.stripe_account)
        pay_payment_method = Pay::Stripe::PaymentMethod.find_or_initialize_by(customer: self, processor_id: payment_method.id)
        attributes = Pay::Stripe::PaymentMethod.extract_attributes(payment_method).merge(default: default, stripe_account: stripe_account)

        transaction(requires_new: true) do
          if default
            payment_methods.where(default: true).where.not(id: pay_payment_method.id).update_all(default: false)
            pay_payment_method.default_will_change!
          end
          pay_payment_method.update!(attributes)
        end
        reset_default_payment_method
        pay_payment_method
      end

      ### Stripe extras

      # Creates and returns a Stripe::PaymentIntent
      def create_payment_intent(amount, options = {})
        args = {
          amount: amount,
          currency: "usd",
          customer: stripe_customer_id,
          expand: Pay::Stripe::Charge::PAYMENT_INTENT_EXPAND,
          return_url: root_url
        }.merge(options)

        stripe_client.v1.payment_intents.create(args, stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Used for creating Stripe Terminal charges
      def terminal_charge(amount, options = {})
        create_payment_intent(amount, options.merge(allowed_payment_method_types: ["card_present"], capture_method: "manual"))
      end

      def create_setup_intent(options = {})
        stripe_client.v1.setup_intents.create({customer: stripe_customer_id, usage: :off_session}.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def invoice!(options = {})
        stripe_client.v1.invoices.create(options.merge(customer: stripe_customer_id), stripe_options).pay
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def preview_invoice(**options)
        stripe_client.v1.invoices.create_preview(options.merge(customer: stripe_customer_id), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Syncs a customer's subscriptions from Stripe to the database.
      # Note that by default canceled subscriptions are NOT returned by Stripe. In order to include them, use `sync_subscriptions(status: "all")`.
      def sync_subscriptions(**options)
        options[:customer] ||= processor_id
        return [] if options[:customer].blank?

        subscriptions = stripe_client.v1.subscriptions.list(options.with_defaults(limit: 100), stripe_options)
        subscriptions.auto_paging_each.map do |subscription|
          Pay::Stripe::Subscription.sync(subscription.id, stripe_account: stripe_account, customer: self)
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # https://stripe.com/docs/api/checkout/sessions/create
      #
      # checkout(mode: "payment")
      # checkout(mode: "setup")
      # checkout(mode: "subscription")
      #
      # checkout(line_items: "price_12345", quantity: 2)
      # checkout(line_items: [{ price: "price_123" }, { price: "price_456" }])
      # checkout(line_items: "price_12345", allow_promotion_codes: true)
      #
      def checkout(**options)
        args = {
          customer: stripe_customer_id,
          mode: "payment"
        }

        # Hosted (the default) checkout sessions require a success_url and cancel_url
        if ["", "hosted_page"].include?(options[:ui_mode].to_s)
          args[:success_url] = merge_session_id_param(options.delete(:success_url) || root_url)
          args[:cancel_url] = merge_session_id_param(options.delete(:cancel_url) || root_url)
        end

        if options[:return_url]
          args[:return_url] = merge_session_id_param(options.delete(:return_url))
        end

        # Line items are optional
        if (line_items = options.delete(:line_items))
          quantity = options.delete(:quantity) || 1

          args[:line_items] = Array.wrap(line_items).map { |item|
            if item.is_a? Hash
              item
            else
              {
                price: item,
                quantity: quantity
              }
            end
          }
        end

        stripe_client.v1.checkout.sessions.create(args.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # https://stripe.com/docs/api/checkout/sessions/create
      #
      # checkout_charge(amount: 15_00, name: "T-shirt", quantity: 2)
      #
      def checkout_charge(amount:, name:, quantity: 1, **options)
        currency = options.delete(:currency) || "usd"
        checkout(
          line_items: {
            price_data: {
              currency: currency,
              product_data: {name: name},
              unit_amount: amount
            },
            quantity: quantity
          },
          **options
        )
      end

      def billing_portal(**options)
        args = {
          customer: stripe_customer_id,
          return_url: options.delete(:return_url) || root_url
        }
        stripe_client.v1.billing_portal.sessions.create(args.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def customer_session(**options)
        args = {customer: stripe_customer_id}
        stripe_client.v1.customer_sessions.create(args.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def authorize(amount, options = {})
        charge(amount, options.merge(capture_method: :manual))
      end

      # Attempts to pay all past_due subscription invoices to bring them back to active state
      # Pass in `status: []` to include other subscription statuses
      def retry_past_due_subscriptions!(status: [:past_due])
        subscriptions.where(status: Array.wrap(status)).each(&:pay_open_invoices)
      end

      # Creates a meter event to bill for usage
      #
      # create_meter_event(:api_request, payload: {value: 1})
      # create_meter_event(:api_request, payload: {token: 7})
      #
      # Usage values go in `payload`. Other keyword options, like `identifier:` or
      # `timestamp:`, are sent to Stripe as top-level meter event params.
      def create_meter_event(event_name, payload: {}, **options)
        stripe_client.v1.billing.meter_events.create({
          event_name: event_name,
          payload: {stripe_customer_id: stripe_customer_id}.merge(payload)
        }.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      private

      # The Stripe::Customer ID, creating the customer on Stripe first if this record doesn't have one yet
      def stripe_customer_id
        processor_id || api_record.id
      end

      def stripe_client
        Pay::Stripe.client(customer: self)
      end

      def stripe_options
        {stripe_account: stripe_account}.compact
      end

      # Includes the `session_id` param for Stripe Checkout with existing params (and makes sure the curly braces aren't escaped)
      def merge_session_id_param(url)
        uri = URI.parse(url)
        uri.query = URI.encode_www_form(URI.decode_www_form(uri.query.to_s).to_h.merge("stripe_checkout_session_id" => "{CHECKOUT_SESSION_ID}").to_a)
        uri.to_s.gsub("%7BCHECKOUT_SESSION_ID%7D", "{CHECKOUT_SESSION_ID}")
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_stripe_customer, Pay::Stripe::Customer
