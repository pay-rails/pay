module Pay
  module Stripe
    module Webhooks
      class ChargeRefunded
        def call(event)
          pay_charge = Pay::Stripe::Charge.sync(event.data.object.id, stripe_account: event.try(:account), customer: Pay::Stripe.find_pay_customer(event.data.object.customer))

          return unless pay_charge && Pay.send_email?(:refund, pay_charge)

          if (refund = refund_for_event(pay_charge.stripe_object, event.data.object))
            pay_charge.send_refund_email(refund)
          else
            Rails.logger.warn "[Pay] No matching refund for charge.refunded on #{pay_charge.processor_id}, skipping email"
          end
        end

        private

        # Refunds are newest first. If the event omits the list, walk back from
        # the current total to the event's total, even for out-of-order delivery.
        def refund_for_event(charge, snapshot)
          return unless charge.refunds

          refund_id = snapshot[:refunds]&.first&.id
          total = charge.amount_refunded
          charge.refunds.auto_paging_each do |refund|
            next if %w[failed canceled].include?(refund.status)
            if refund_id
              return refund if refund.id == refund_id
              next
            end

            break if total < snapshot.amount_refunded
            return refund if total == snapshot.amount_refunded
            total -= refund.amount
          end
          nil
        end
      end
    end
  end
end
