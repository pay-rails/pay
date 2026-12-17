module Pay
  module Stripe
    class Subscription < Pay::Subscription
      extend Pay::Sync

      attr_writer :api_record

      TERMINAL_STATUSES = Pay.make_shareable(%w[canceled incomplete_expired])

      # Stripe can retry an invoice or resume collection after access has stopped.
      scope :cancelable, -> { not_ended.where.not(status: TERMINAL_STATUSES) }

      def cancel_on_destroy?
        !ended? && !TERMINAL_STATUSES.include?(status)
      end

      def cancel_after_owner_destroy!
        super
      rescue Pay::Stripe::Error => error
        raise unless Pay::Stripe::CancelSubscriptionJob.perform_later(id)
        Rails.logger.warn "[Pay] Retrying cancellation of Stripe subscription #{processor_id}: #{error.message}"
      end

      def self.sync_from_checkout_session(session_id, stripe_account: nil)
        Pay.deprecator.warn "Pay::Stripe::Subscription.sync_from_checkout_session is deprecated, use Pay::Stripe.sync_checkout_session instead"
        Pay::Stripe.sync_checkout_session(session_id, stripe_account: stripe_account)
      end

      def self.sync(subscription_id, object: nil, name: nil, stripe_account: nil, customer: nil, retries: 1)
        sync_with_retries(retries: retries) do
          subscription = object || Pay::Stripe.client(customer: customer).v1.subscriptions.retrieve(subscription_id, expand_options, {stripe_account: stripe_account}.compact)
          return unless (pay_customer = find_pay_customer(subscription.customer, customer: customer))
          stripe_account ||= pay_customer.stripe_account

          attributes = {
            object: subscription.to_hash,
            application_fee_percent: subscription.application_fee_percent,
            created_at: Time.at(subscription.created),
            processor_plan: subscription.items.first.price.id,
            quantity: subscription.items.first.try(:quantity) || 0,
            status: subscription.status,
            stripe_account: stripe_account,
            metadata: subscription.metadata,
            metered: false,
            pause_behavior: subscription.pause_collection&.behavior,
            pause_resumes_at: (subscription.pause_collection&.resumes_at ? Time.at(subscription.pause_collection&.resumes_at) : nil),
            payment_method_id: nil,
            current_period_start: (subscription.items.first.current_period_start ? Time.at(subscription.items.first.current_period_start) : nil),
            current_period_end: (subscription.items.first.current_period_end ? Time.at(subscription.items.first.current_period_end) : nil)
          }

          # Subscriptions that have ended should have their trial ended at the
          # same time if they were still on trial (if you cancel a
          # subscription, your are cancelling your trial as well at the same
          # instant). This avoids canceled subscriptions responding `true`
          # to #on_trial? due to the `trial_ends_at` being left set in the
          # future.
          if subscription.trial_end
            trial_ended_at = [subscription.ended_at, subscription.trial_end].compact.min
            attributes[:trial_ends_at] = Time.at(trial_ended_at)
          else
            attributes[:trial_ends_at] = nil
          end

          subscription.items.auto_paging_each do |subscription_item|
            next if attributes[:metered]
            attributes[:metered] = true if subscription_item.price.try(:recurring).try(:usage_type) == "metered"
          end

          attributes[:ends_at] = if subscription.ended_at
            # Fully cancelled subscription
            Time.at(subscription.ended_at)
          elsif subscription.cancel_at
            # subscription cancelling in the future
            Time.at(subscription.cancel_at)
          elsif subscription.cancel_at_period_end
            # Subscriptions cancelling in the future
            Time.at(subscription.items.first.current_period_end)
          end

          # Sync payment method if directly attached to subscription
          if subscription.default_payment_method
            if subscription.default_payment_method.is_a? String
              Pay::Stripe::PaymentMethod.sync(subscription.default_payment_method, stripe_account: stripe_account, customer: pay_customer)
              attributes[:payment_method_id] = subscription.default_payment_method
            else
              Pay::Stripe::PaymentMethod.sync(subscription.default_payment_method.id, object: subscription.default_payment_method, stripe_account: stripe_account, customer: pay_customer)
              attributes[:payment_method_id] = subscription.default_payment_method.id
            end
          end

          # Update or create the subscription
          pay_subscription = find_by(customer: pay_customer, processor_id: subscription.id)
          if pay_subscription&.pause_behavior != attributes[:pause_behavior]
            attributes[:pause_starts_at] = (Time.at(subscription.items.first.current_period_end) if attributes[:pause_behavior] == "void")
          end

          if pay_subscription
            pay_subscription.with_lock { pay_subscription.update!(attributes) }
          else
            # Allow setting the subscription name in metadata, otherwise use the default
            name ||= subscription.metadata["pay_name"] || Pay.default_product_name
            pay_subscription = create!(attributes.merge(customer: pay_customer, name: name, processor_id: subscription.id))
          end

          # Cache the Stripe subscription on the Pay::Subscription that we return
          pay_subscription.api_record = subscription

          # Sync the latest charge if we already have it loaded (like during subscrbe), otherwise, let webhooks take care of creating it
          if (invoice = subscription.try(:latest_invoice))
            Array(invoice.try(:payments)).each do |invoice_payment|
              next unless invoice_payment.status == "paid"

              case invoice_payment.payment.type
              when "payment_intent"
                Pay::Stripe::Charge.sync_payment_intent(invoice_payment.payment.payment_intent, stripe_account: stripe_account, customer: pay_customer)
              when "charge"
                Pay::Stripe::Charge.sync(invoice_payment.payment.charge, stripe_account: stripe_account, customer: pay_customer)
              end
            end
          end

          pay_subscription
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      EXPAND = Pay.make_shareable([
        "default_payment_method",
        "discounts",
        "latest_invoice.confirmation_secret",
        "latest_invoice.payments",
        "latest_invoice.total_discount_amounts.discount",
        "pending_setup_intent",
        "schedule"
      ])

      # Common expand options for all requests that create, retrieve, or update a Stripe Subscription
      def self.expand_options(params = {})
        params.merge(expand: Array(params[:expand]) | EXPAND)
      end

      def stripe_object
        sync! if object.nil?
        Pay::Stripe.construct_from(::Stripe::Subscription, object, customer: customer, stripe_account: stripe_account)
      end

      def sync!(**options)
        synced = self.class.sync(processor_id, **options.with_defaults(stripe_account: stripe_account, customer: customer))
        reload
        @api_record = nil
        if synced == self
          # Webhook objects may only have IDs where payment helpers need expanded objects.
          record = synced.api_record
          @api_record = record unless record[:latest_invoice].is_a?(String) || record[:pending_setup_intent].is_a?(String)
        end
        self
      end

      def api_record(id: processor_id, **options)
        @api_record ||= stripe_client.v1.subscriptions.retrieve(id, expand_options(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Returns a SetupIntent or PaymentIntent client secret for the subscription
      def client_secret
        api_record&.pending_setup_intent&.client_secret || api_record&.latest_invoice&.confirmation_secret&.client_secret
      end

      # Subscriptions paid by sending invoices aren't charged automatically
      def send_invoice?
        object&.dig("collection_method") == "send_invoice"
      end

      # Sets the default_payment_method on a subscription
      # Pass an empty string to unset
      def update_payment_method(id)
        @api_record = stripe_client.v1.subscriptions.update(processor_id, {default_payment_method: id}.merge(expand_options), stripe_options)
        update(payment_method_id: @api_record.default_payment_method&.id)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Marks a subscription to cancel at period end
      #
      # If subscription is already past_due, the subscription will be cancelled immediately
      # To disable this, pass past_due_cancel_now: false
      def cancel(**options)
        return if canceled?

        if past_due? && options.fetch(:past_due_cancel_now, true)
          cancel_now!
        else
          @api_record = stripe_client.v1.subscriptions.update(processor_id, {cancel_at_period_end: true}.merge(expand_options), stripe_options)
          update(ends_at: Time.at(@api_record.cancel_at))
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Cancels a subscription immediately
      #
      # cancel_now!(prorate: true)
      # cancel_now!(invoice_now: true)
      def cancel_now!(**options)
        return if canceled? && ends_at.past?

        @api_record = stripe_client.v1.subscriptions.cancel(processor_id, expand_options(options), stripe_options)
        update(
          trial_ends_at: (@api_record.trial_end ? Time.at(@api_record.trial_end) : nil),
          ends_at: Time.at(@api_record.ended_at),
          status: @api_record.status
        )
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # This updates a SubscriptionItem's quantity in Stripe
      #
      # Defaults to the first SubscriptionItem. Pass subscription_item_id: to update a different one
      # (Stripe no longer accepts a top-level quantity on the subscription itself)
      def change_quantity(quantity, **options)
        raise Pay::Stripe::Error, "Save pending subscription changes before changing quantity" if has_changes_to_save?

        sync! if object.nil?
        subscription_item_id = options.delete(:subscription_item_id) || object.dig("items", "data", 0, "id")
        updated_item = stripe_client.v1.subscription_items.update(subscription_item_id, options.merge(quantity: quantity), stripe_options)
        @api_record = nil

        with_lock do
          items = object.dig("items", "data")
          if (item = items.find { |entry| entry["id"] == updated_item.id })
            item["quantity"] = updated_item.quantity
            self.quantity = updated_item.quantity if item == items.first
          end
          save
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def on_grace_period?
        (ends_at? && ends_at > Time.current) || (paused? && will_pause?)
      end

      def pause_active?
        paused? && (pause_starts_at.nil? || Time.current.after?(pause_starts_at))
      end

      def will_pause?
        pause_starts_at? && Time.current < pause_starts_at
      end

      def paused?
        status_paused? || pause_behavior_void?
      end

      # Pauses a Stripe subscription
      #
      # pause(behavior: "mark_uncollectible")
      # pause(behavior: "keep_as_draft")
      # pause(behavior: "void")
      # pause(behavior: "mark_uncollectible", resumes_at: 1.month.from_now)
      #
      # `void` - If you can’t provide your services for a certain period of time, you can void invoices that are created by your subscriptions so that your customers aren’t charged.
      # `keep_as_draft` - If you want to temporarily offer your services for free and collect payments later
      # `mark_uncollectible` - If you want to offer your services for free
      #
      # pause_behavior of `void` is considered active until the end of the current period and not active after that. The current_period_end is stored as `pause_starts_at`
      # Other pause_behaviors do not set `pause_starts_at` because they are used for offering free services
      #
      # https://docs.stripe.com/billing/subscriptions/pause-payment
      def pause(**options)
        attributes = {pause_collection: options.reverse_merge(behavior: "void")}
        @api_record = stripe_client.v1.subscriptions.update(processor_id, attributes.merge(expand_options), stripe_options)
        behavior = @api_record.pause_collection&.behavior
        update(
          pause_behavior: behavior,
          pause_resumes_at: (@api_record.pause_collection&.resumes_at ? Time.at(@api_record.pause_collection&.resumes_at) : nil),
          pause_starts_at: ((behavior == "void") ? Time.at(@api_record.items.first.current_period_end) : nil)
        )
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Unpauses a subscription
      #
      # https://docs.stripe.com/billing/subscriptions/pause-payment#unpausing
      def unpause(**options)
        @api_record = stripe_client.v1.subscriptions.update(processor_id, expand_options({pause_collection: ""}.merge(options)), stripe_options)
        update(
          pause_behavior: nil,
          pause_resumes_at: nil,
          pause_starts_at: nil
        )
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def resumable?
        on_grace_period? || paused?
      end

      # Resumes a subscription that is on its grace period or paused
      #
      # Subscriptions with a `paused` status are billed immediately and stay paused until that invoice is paid
      # Raises Pay::InvalidPaymentMethod or Pay::ActionRequired if that payment needs a payment method or authentication
      #
      # resume(billing_cycle_anchor: "unchanged")
      #
      # https://docs.stripe.com/api/subscriptions/resume
      def resume(**options)
        unless resumable?
          raise Error, "You can only resume subscriptions that are paused or within their grace period."
        end

        if status_paused?
          @api_record = stripe_client.v1.subscriptions.resume(processor_id, expand_options(options), stripe_options)
        elsif paused?
          unpause(**options, **(canceled? ? {cancel_at_period_end: false} : {}))
        else
          @api_record = stripe_client.v1.subscriptions.update(processor_id, expand_options({
            trial_end: (on_trial? ? trial_ends_at.to_i : "now"),
            cancel_at_period_end: false
          }.merge(options)), stripe_options)
        end
        update(ends_at: nil, status: @api_record.status)

        # Stripe resumes successfully even when the payment fails, leaving the subscription paused
        validate_latest_payment if status_paused?
        true
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def swap(plan, **options)
        raise ArgumentError, "plan must be a string" unless plan.is_a?(String)

        prorate = options.delete(:prorate) { true }
        proration_behavior = options.delete(:proration_behavior) || (prorate ? "always_invoice" : "none")

        # Stripe 20 takes billing_cycle_anchor as {type: "now"} on updates, so convert the old "now" / "unchanged" form
        if options[:billing_cycle_anchor].is_a?(String) || options[:billing_cycle_anchor].is_a?(Symbol)
          options[:billing_cycle_anchor] = {type: options[:billing_cycle_anchor].to_s}
        end

        # Flexible billing mode keeps the anchor when the interval changes (monthly to yearly bills a partial year),
        # so start the new interval today like classic mode does
        if !options.key?(:billing_cycle_anchor) && !on_trial? && interval_changes?(plan)
          options[:billing_cycle_anchor] = {type: "now"}
        end

        @api_record = stripe_client.v1.subscriptions.update(
          processor_id,
          expand_options({
            cancel_at_period_end: false,
            items: [{id: subscription_items.first.id, plan: plan, quantity: quantity}],
            proration_behavior: proration_behavior,
            trial_end: (on_trial? ? trial_ends_at.to_i : "now")
          }.merge(options)), stripe_options
        )

        sync!(object: @api_record)

        # Sync already fetched the PaymentIntent for paid invoices. Open invoices may still need SCA.
        validate_latest_payment unless api_record.latest_invoice&.status == "paid"

        self
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def subscription_items
        stripe_object.items
      end

      # Returns the first metered subscription item
      def metered_subscription_item
        subscription_items.auto_paging_each do |subscription_item|
          return subscription_item if subscription_item.price.try(:recurring).try(:usage_type) == "metered"
        end
      end

      def preview_invoice(**options)
        stripe_client.v1.invoices.create_preview(options.merge(subscription: processor_id), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Retries the latest invoice for a Past Due subscription and attempts to pay it
      def retry_failed_payment(payment_intent_id: nil)
        payment_intent_id ||= api_record.latest_invoice.payments.first.payment.payment_intent
        payment_intent = stripe_client.v1.payment_intents.retrieve(payment_intent_id, {}, stripe_options)

        payment_intent = if payment_intent.status == "requires_payment_method"
          payment_method = customer.reload_default_payment_method
          raise Pay::Stripe::Error, "no default payment method to retry the payment with" if payment_method.nil?

          stripe_client.v1.payment_intents.confirm(payment_intent_id, {payment_method: payment_method.processor_id}, stripe_options)
        else
          stripe_client.v1.payment_intents.confirm(payment_intent_id, {}, stripe_options)
        end
        Pay::Payment.new(payment_intent, stripe_account: stripe_account).validate
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Looks up open invoices for a subscription and attempts to pay them off-session
      def pay_open_invoices
        stripe_client.v1.invoices.list({subscription: processor_id, status: :open}, stripe_options).auto_paging_each do |invoice|
          stripe_client.v1.invoices.pay(invoice.id, {off_session: true}, stripe_options)
        rescue ::Stripe::CardError => e
          Rails.logger.info "Retrying open invoice #{invoice.id} for #{processor_id} failed: #{e.message}"
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Returns the Stripe::PaymentIntent for the latest invoice, if there is one
      def latest_payment
        payment_intent_id = api_record.latest_invoice&.payments&.first&.payment&.payment_intent
        stripe_client.v1.payment_intents.retrieve(payment_intent_id, {}, stripe_options) if payment_intent_id
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      private

      # Stripe sets the status to `paused` when a trial ends without a payment method
      def status_paused?
        status == "paused"
      end

      # Pausing collection with `void` leaves the status unchanged
      def pause_behavior_void?
        pause_behavior == "void"
      end

      # Raises Pay::InvalidPaymentMethod or Pay::ActionRequired if the latest invoice's payment is incomplete
      def validate_latest_payment
        if (payment_intent = latest_payment)
          Pay::Payment.new(payment_intent, stripe_account: stripe_account).validate
        end
      end

      def stripe_client
        Pay::Stripe.client(customer: customer)
      end

      def stripe_options
        {stripe_account: stripe_account}.compact
      end

      def expand_options(params = {})
        self.class.expand_options(params)
      end

      def interval_changes?(plan)
        if (current = subscription_items.first.price.try(:recurring))
          requested = stripe_client.v1.prices.retrieve(plan, {}, stripe_options).recurring
          requested.present? && [current.interval, current.interval_count] != [requested.interval, requested.interval_count]
        end
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_stripe_subscription, Pay::Stripe::Subscription
