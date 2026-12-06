# frozen_string_literal: true

module Pay
  module Stripe
    class Error < Pay::Error
    end

    module Webhooks
      autoload :AccountUpdated, "pay/stripe/webhooks/account_updated"
      autoload :ChargeRefunded, "pay/stripe/webhooks/charge_refunded"
      autoload :ChargeSucceeded, "pay/stripe/webhooks/charge_succeeded"
      autoload :ChargeUpdated, "pay/stripe/webhooks/charge_updated"
      autoload :CheckoutSessionCompleted, "pay/stripe/webhooks/checkout_session_completed"
      autoload :CheckoutSessionAsyncPaymentSucceeded, "pay/stripe/webhooks/checkout_session_async_payment_succeeded"
      autoload :CustomerDeleted, "pay/stripe/webhooks/customer_deleted"
      autoload :CustomerUpdated, "pay/stripe/webhooks/customer_updated"
      autoload :InvoiceUpdated, "pay/stripe/webhooks/invoice_updated"
      autoload :PaymentActionRequired, "pay/stripe/webhooks/payment_action_required"
      autoload :PaymentFailed, "pay/stripe/webhooks/payment_failed"
      autoload :PaymentIntentSucceeded, "pay/stripe/webhooks/payment_intent_succeeded"
      autoload :PaymentMethodAttached, "pay/stripe/webhooks/payment_method_attached"
      autoload :PaymentMethodDetached, "pay/stripe/webhooks/payment_method_detached"
      autoload :PaymentMethodUpdated, "pay/stripe/webhooks/payment_method_updated"
      autoload :SubscriptionCreated, "pay/stripe/webhooks/subscription_created"
      autoload :SubscriptionDeleted, "pay/stripe/webhooks/subscription_deleted"
      autoload :SubscriptionRenewing, "pay/stripe/webhooks/subscription_renewing"
      autoload :SubscriptionUpdated, "pay/stripe/webhooks/subscription_updated"
      autoload :SubscriptionTrialWillEnd, "pay/stripe/webhooks/subscription_trial_will_end"
    end

    extend Env

    # context is optional: the account (acct_...) that API requests act on when private_key is a Stripe
    # Organizations API key. https://docs.stripe.com/keys/organization-api-keys
    credential :public_key, :private_key, :context, :signing_secret, :webhook_receive_test_events

    REQUIRED_VERSION = "~> 21"

    # A list of database model names that include Pay
    # Used for safely looking up models with client_reference_id
    class << self
      attr_accessor :model_names
    end
    self.model_names = Set.new

    # An optional callable returning Stripe::StripeClient options (api_key:, stripe_version:, etc.) for apps with more
    # than one Stripe account. They're merged over the global Stripe configuration; returning nil uses it unchanged.
    # Pay sets the Connect account itself, so the options can't include stripe_account.
    # A callable that takes keywords is passed the Pay::Customer the request is for, which is nil when Pay doesn't know it yet.
    #
    #   Pay::Stripe.client_options = -> { {api_key: Current.brand.stripe_api_key} if Current.brand }
    #   Pay::Stripe.client_options = ->(customer: nil, **) { ... }
    class << self
      attr_accessor :client_options
    end

    # Set to true when customers have one payment method for all their subscriptions, like a billing page with a
    # single "Update payment method" button. When a customer sets a new default payment method, their subscriptions
    # stop using the one set on the subscription (Stripe Checkout sets one) and switch to the new default. The payment
    # method a customer pays an invoice with, including on Stripe's hosted invoice page, is kept for the subscription.
    #
    #   Pay::Stripe.apply_payment_method_to_subscriptions = true
    class << self
      attr_accessor :apply_payment_method_to_subscriptions
    end

    # The Stripe::StripeClient for a Stripe API request. Building a client is cheap, so one is created per request
    # instead of being shared across threads and Ractors.
    #
    # Pay passes the Connect account with each request ({stripe_account: "acct_..."}) rather than setting it on the
    # client: stripe-ruby keeps one HTTP connection pool per client configuration, so a client per connected account
    # would open a new connection for every account.
    def self.client(customer: nil)
      options = default_client_options.merge(app_client_options(customer) || {})
      ::Stripe::StripeClient.new(options.delete(:api_key), **options)
    end

    # Rebuilds a Stripe object from JSON Pay stored or received in a webhook, with the customer's API key and the
    # Connect account, so requests it makes (like paging through a list) go to the same account.
    # Stripe objects only keep api_key and stripe_account; their requests use the global configuration for the rest.
    def self.construct_from(klass, data, customer: nil, stripe_account: nil)
      klass.construct_from(data, {api_key: app_client_options(customer)&.dig(:api_key), stripe_account: stripe_account}.compact)
    end

    # Objects in the event make requests, like paging through a list, with the customer's API key on the Connect account that sent it
    def self.construct_from_webhook_event(event)
      # customer.* events carry the customer itself, other objects reference it
      object = event.dig("data", "object") || {}
      customer_id = (object["object"] == "customer") ? object["id"] : object["customer"]
      construct_from(::Stripe::Event, event, customer: find_pay_customer(customer_id), stripe_account: event["account"])
    end

    def self.app_client_options(customer)
      return unless client_options

      options = if client_options.respond_to?(:arity) && client_options.arity.zero?
        client_options.call
      else
        client_options.call(customer: customer)
      end

      # Otherwise platform requests, like Merchant transfers, would be sent as the connected account
      if options&.key?(:stripe_account)
        raise ArgumentError, "Pay::Stripe.client_options can't set stripe_account. Pay sets the Connect account from the customer, charge or subscription."
      end

      options
    end
    private_class_method :app_client_options

    # StripeClient doesn't read the global client options (API base, version, etc.) itself, so copy them over
    # so requests match what the legacy class methods sent.
    def self.default_client_options
      config = ::Stripe.config
      {
        api_key: config.api_key,
        stripe_account: config.stripe_account,
        stripe_context: config.stripe_context,
        stripe_version: config.api_version,
        api_base: config.api_base,
        uploads_base: config.uploads_base,
        connect_base: config.connect_base,
        meter_events_base: config.meter_events_base,
        client_id: config.client_id
      }
    end
    private_class_method :default_client_options

    def self.enabled?
      return false unless Pay.enabled_processors.include?(:stripe) && defined?(::Stripe)

      Pay::Engine.version_matches?(required: REQUIRED_VERSION, current: ::Stripe::VERSION) || (raise "[Pay] stripe gem must be version #{REQUIRED_VERSION}")
    end

    def self.setup
      ::Stripe.api_key ||= private_key

      # When private_key is a Stripe Organizations API key (sk_org_...),
      # every request must identify the target account with the
      # Stripe-Context header. stripe-ruby applies this configuration to all
      # requests automatically. Regular account keys set no context and are
      # unaffected. https://docs.stripe.com/keys/organization-api-keys
      # (Assigned through Stripe.config: the Stripe module delegates
      # stripe_account but not stripe_context.)
      ::Stripe.config.stripe_context = context if context

      # Used by Stripe to identify Pay for support
      ::Stripe.set_app_info("PayRails", partner_id: "pp_partner_IqhY0UExnJYLxg", version: Pay::VERSION, url: "https://github.com/pay-rails/pay")

      # Automatically retry requests that fail
      # This automatically includes idempotency keys in the request to guarantee that retires are safe
      # https://github.com/stripe/stripe-ruby#configuring-automatic-retries
      ::Stripe.max_network_retries = 2
    end

    def self.webhook_receive_test_events
      ActiveModel::Type::Boolean.new.cast(super) != false
    end

    def self.configure_webhooks
      Pay::Webhooks.configure do |events|
        # Listen to the charge event to make sure we get non-subscription
        # purchases as well. Invoice is only for subscriptions and manual creation
        # so it does not include individual charges.
        events.subscribe "stripe.charge.refunded", Pay::Stripe::Webhooks::ChargeRefunded.new
        events.subscribe "stripe.charge.succeeded", Pay::Stripe::Webhooks::ChargeSucceeded.new
        events.subscribe "stripe.charge.updated", Pay::Stripe::Webhooks::ChargeUpdated.new

        events.subscribe "stripe.payment_intent.succeeded", Pay::Stripe::Webhooks::PaymentIntentSucceeded.new

        # Warn user of upcoming charges for their subscription. This is handy for
        # notifying annual users their subscription will renew shortly.
        # This probably should be ignored for monthly subscriptions.
        events.subscribe "stripe.invoice.upcoming", Pay::Stripe::Webhooks::SubscriptionRenewing.new

        # Ensures the local stripe_object is up-to-date anytime the API's record is updated.
        events.subscribe "stripe.invoice.updated", Pay::Stripe::Webhooks::InvoiceUpdated.new

        # Payment action is required to process an invoice
        events.subscribe "stripe.invoice.payment_action_required", Pay::Stripe::Webhooks::PaymentActionRequired.new

        # If an invoice payment fails, we want to notify the user via email to update their payment details
        events.subscribe "stripe.invoice.payment_failed", Pay::Stripe::Webhooks::PaymentFailed.new

        # If a subscription is manually created on Stripe, we want to sync
        events.subscribe "stripe.customer.subscription.created", Pay::Stripe::Webhooks::SubscriptionCreated.new

        # If the plan, quantity, or trial ending date is updated on Stripe, we want to sync
        events.subscribe "stripe.customer.subscription.updated", Pay::Stripe::Webhooks::SubscriptionUpdated.new

        # When a customers subscription is canceled, we want to update our records
        events.subscribe "stripe.customer.subscription.deleted", Pay::Stripe::Webhooks::SubscriptionDeleted.new

        # When a customers subscription trial period is 3 days from ending or ended immediately this event is fired
        events.subscribe "stripe.customer.subscription.trial_will_end", Pay::Stripe::Webhooks::SubscriptionTrialWillEnd.new

        # Monitor changes for customer's default card changing and invoice credit updates
        events.subscribe "stripe.customer.updated", Pay::Stripe::Webhooks::CustomerUpdated.new

        # If a customer was deleted in Stripe, their subscriptions should be cancelled
        events.subscribe "stripe.customer.deleted", Pay::Stripe::Webhooks::CustomerDeleted.new

        # If a customer's payment source was deleted in Stripe, we should update as well
        events.subscribe "stripe.payment_method.attached", Pay::Stripe::Webhooks::PaymentMethodAttached.new
        events.subscribe "stripe.payment_method.updated", Pay::Stripe::Webhooks::PaymentMethodUpdated.new
        events.subscribe "stripe.payment_method.automatically_updated", Pay::Stripe::Webhooks::PaymentMethodUpdated.new
        events.subscribe "stripe.payment_method.card_automatically_updated", Pay::Stripe::Webhooks::PaymentMethodUpdated.new
        events.subscribe "stripe.payment_method.detached", Pay::Stripe::Webhooks::PaymentMethodDetached.new

        # If an account is updated in stripe, we should update it as well
        events.subscribe "stripe.account.updated", Pay::Stripe::Webhooks::AccountUpdated.new

        # Handle subscriptions in Stripe Checkout Sessions
        events.subscribe "stripe.checkout.session.completed", Pay::Stripe::Webhooks::CheckoutSessionCompleted.new
        events.subscribe "stripe.checkout.session.async_payment_succeeded", Pay::Stripe::Webhooks::CheckoutSessionAsyncPaymentSucceeded.new
      end
    end

    def self.to_client_reference_id(record)
      raise ArgumentError, "#{record.class.name} does not include Pay. Allowed models: #{model_names.to_a.join(", ")}" unless model_names.include?(record.class.name)
      [record.class.name, record.id].join("_")
    end

    def self.find_by_client_reference_id(client_reference_id)
      # If there is a client reference ID, make sure we have a Pay::Customer record
      # client_reference_id should be in the format of "User/1"
      model_name, id = client_reference_id.split("_", 2)

      # Only allow model names that use Pay
      return unless model_names.include?(model_name)

      model_name.constantize.find(id)
    rescue ActiveRecord::RecordNotFound
      Rails.logger.error "[Pay] Unable to locate record with: #{client_reference_id}"
      nil
    end

    # The Pay::Customer for a Stripe customer ID, or nil when it's blank or Pay doesn't have it.
    # Stripe customer IDs are unique across Stripe accounts, so this finds the customer whichever account sent a webhook.
    def self.find_pay_customer(customer_id)
      Pay::Customer.find_by(processor: :stripe, processor_id: customer_id) if customer_id.present?
    end

    # Subscriptions aren't always immediately associated, so we want to retry by default
    def self.sync_checkout_session(session_id, stripe_account: nil, customer: nil, try: 0, retries: 5)
      checkout_session ||= Pay::Stripe.client(customer: customer).v1.checkout.sessions.retrieve(session_id, {expand: ["payment_intent.latest_charge"]}, {stripe_account: stripe_account}.compact)
      pay_customer ||= customer || find_pay_customer(checkout_session.customer)

      case checkout_session.mode
      when "payment"
        if (id = checkout_session.payment_intent.try(:latest_charge)&.id)
          Pay::Stripe::Charge.sync(id, stripe_account: stripe_account, customer: pay_customer, retries: 5)
        end
      when "subscription"
        if (id = checkout_session.subscription)
          Pay::Stripe::Subscription.sync(id, stripe_account: stripe_account, customer: pay_customer)
        end
      when "setup"
        if (id = checkout_session.setup_intent)
          Pay::Stripe::PaymentMethod.sync_setup_intent(id, stripe_account: stripe_account, customer: pay_customer)
        end
      end
    rescue ::Stripe::StripeError, Pay::Stripe::Error => e
      try += 1
      if [e, e.cause].any?(::Stripe::InvalidRequestError) && try <= retries
        sleep 0.15 * try
        retry
      elsif e.is_a?(Pay::Stripe::Error)
        raise
      else
        raise Pay::Stripe::Error, e
      end
    end
  end
end
