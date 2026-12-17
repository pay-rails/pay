module Pay
  module Stripe
    class Charge < Pay::Charge
      extend Pay::Sync

      EXPAND = Pay.make_shareable(["balance_transaction", "payment_intent", "refunds.data.balance_transaction"])
      PAYMENT_INTENT_EXPAND = Pay.make_shareable(EXPAND.map { |option| "latest_charge.#{option}" })

      delegate :amount_captured, :payment_intent, to: :stripe_object, allow_nil: true

      store_accessor :data, :stripe_invoice
      store_accessor :data, :stripe_receipt_url
      store_accessor :data, :stripe_refund_email_ids

      def self.sync_payment_intent(id, stripe_account: nil, customer: nil)
        payment_intent = Pay::Stripe.client(customer: customer).v1.payment_intents.retrieve(id, {}, {stripe_account: stripe_account}.compact)
        sync(payment_intent.latest_charge, stripe_account: stripe_account, customer: customer)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def self.sync(charge_id, object: nil, stripe_account: nil, customer: nil, retries: 1)
        sync_with_retries(retries: retries) do
          charge = object || Pay::Stripe.client(customer: customer).v1.charges.retrieve(charge_id, {expand: EXPAND}, {stripe_account: stripe_account}.compact)
          return unless (pay_customer = find_pay_customer(charge.customer, customer: customer))
          stripe_account ||= pay_customer.stripe_account

          payment_method = charge.payment_method_details.try(charge.payment_method_details.type)
          attrs = {
            object: charge.to_hash,
            amount: charge.amount_captured.to_i.positive? ? charge.amount_captured : charge.amount,
            amount_refunded: charge.amount_refunded,
            application_fee_amount: charge.application_fee_amount,
            bank: payment_method.try(:bank_name) || payment_method.try(:bank), # eps, fpx, ideal, p24, acss_debit, etc
            brand: payment_method.try(:brand)&.capitalize,
            created_at: Time.at(charge.created),
            currency: charge.currency,
            exp_month: payment_method.try(:exp_month).to_s,
            exp_year: payment_method.try(:exp_year).to_s,
            last4: payment_method.try(:last4).to_s,
            metadata: charge.metadata,
            payment_method_type: charge.payment_method_details.type,
            stripe_account: stripe_account,
            stripe_receipt_url: charge.receipt_url
          }

          # Associate charge with subscription if we can
          if charge.payment_intent.present?
            client = Pay::Stripe.client(customer: pay_customer)
            invoice_payments = client.v1.invoice_payments.list({payment: {type: :payment_intent, payment_intent: charge.payment_intent}, status: :paid}, {stripe_account: stripe_account}.compact)
            if invoice_payments.any?
              invoice = client.v1.invoices.retrieve(invoice_payments.first.invoice, {expand: ["total_discount_amounts.discount.source.coupon"]}, {stripe_account: stripe_account}.compact)
              attrs[:stripe_invoice] = invoice.to_hash
              attrs[:subtotal] = invoice.subtotal
              attrs[:tax] = invoice.total - invoice.total_excluding_tax.to_i
              if (subscription = invoice.parent.try(:subscription_details).try(:subscription))
                attrs[:subscription] = pay_customer.subscriptions.find_by(processor_id: subscription)
              end
            end
          end

          # Update or create the charge
          if (pay_charge = find_by(customer: pay_customer, processor_id: charge.id))
            pay_charge.with_lock do
              # An earlier request can finish syncing after a later capture.
              next if pay_charge.object&.dig("amount_captured").to_i > charge.amount_captured.to_i
              next if pay_charge.object&.dig("captured") && charge.captured == false

              pay_charge.update!(attrs)
            end
            pay_charge
          else
            create!(attrs.merge(customer: pay_customer, processor_id: charge.id))
          end
        end
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def api_record
        stripe_client.v1.charges.retrieve(processor_id, {expand: EXPAND}, stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Issues a CreditNote if there's an invoice, otherwise uses a Refund
      # This allows Tax to be handled properly
      #
      # https://stripe.com/docs/api/credit_notes/create
      # https://stripe.com/docs/api/refunds/create
      #
      # refund!
      # refund!(5_00)
      # refund!(5_00, refund_application_fee: true)
      def refund!(amount_to_refund = nil, **options)
        if data["stripe_invoice"].present?
          amount_to_refund ||= remaining_refundable_amount
          description = options.delete(:description) || I18n.t("pay.refund")
          lines = [{type: :custom_line_item, description: description, quantity: 1, unit_amount: amount_to_refund}]
          credit_note = credit_note!(
            **options.with_defaults(lines: lines),
            refund_amount: amount_to_refund,
            expand: ["refunds.refund.charge"]
          )
          refunded = credit_note.refunds.first.refund.charge.amount_refunded
        else
          # Omitting amount lets Stripe refund the remaining balance in one request.
          options[:amount] = amount_to_refund unless amount_to_refund.nil?
          refund = stripe_client.v1.refunds.create(options.merge(charge: processor_id, expand: ["charge"]), stripe_options)
          refunded = refund.charge.amount_refunded
        end
        update!(amount_refunded: refunded)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # Adds a credit note to a Stripe Invoice
      def credit_note!(**options)
        invoice_id = data.dig("stripe_invoice", "id")
        raise Pay::Stripe::Error, "no Stripe Invoice on Pay::Charge" if invoice_id.blank?

        stripe_client.v1.credit_notes.create({invoice: invoice_id}.merge(options), stripe_options)
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      # https://stripe.com/docs/payments/capture-later
      #
      # capture
      # capture(amount_to_capture: 15_00)
      def capture(**options)
        raise Pay::Stripe::Error, "no payment_intent on charge" unless payment_intent.present?
        payment_intent_id = payment_intent.is_a?(::Stripe::PaymentIntent) ? payment_intent.id : payment_intent
        stripe_client.v1.payment_intents.capture(payment_intent_id, options, stripe_options)
        sync!
      rescue ::Stripe::StripeError => e
        raise Pay::Stripe::Error, e
      end

      def captured?
        amount_captured > 0
      end

      # An interim capture can have funds without being final, and a released hold can be final without funds.
      def send_receipt_if_captured
        send_receipt if object&.dig("captured") && object["amount_captured"].to_i.positive?
      end

      def send_refund_email(refund)
        claimed = with_lock do
          ids = Array(stripe_refund_email_ids)
          update!(stripe_refund_email_ids: ids + [refund.id]) unless ids.include?(refund.id)
        end
        return unless claimed

        job = Pay.mailer.with(pay_customer: customer, pay_charge: self, refund_amount: refund.amount).refund.deliver_later
        raise ActiveJob::EnqueueError, "Failed to enqueue refund email for charge #{id}" unless job
        job
      rescue
        with_lock { update!(stripe_refund_email_ids: Array(stripe_refund_email_ids) - [refund.id]) } if claimed
        raise
      end

      def stripe_invoice
        if (value = data.dig("stripe_invoice"))
          Pay::Stripe.construct_from(::Stripe::Invoice, value, customer: customer, stripe_account: stripe_account)
        end
      end

      def stripe_object
        sync! if object.nil?
        Pay::Stripe.construct_from(::Stripe::Charge, object, customer: customer, stripe_account: stripe_account)
      end

      def sync!(**options)
        super(**options.with_defaults(stripe_account: stripe_account, customer: customer))
      end

      private

      # Credit notes need an explicit amount even if a refund webhook is still on its way.
      def remaining_refundable_amount
        charge = stripe_client.v1.charges.retrieve(processor_id, {}, stripe_options)
        remaining = charge.amount_captured - charge.amount_refunded
        raise Pay::Stripe::Error, "No captured amount left to refund" unless remaining.positive?

        remaining
      end

      def stripe_client
        Pay::Stripe.client(customer: customer)
      end

      def stripe_options
        {stripe_account: stripe_account}.compact
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_stripe_charge, Pay::Stripe::Charge
