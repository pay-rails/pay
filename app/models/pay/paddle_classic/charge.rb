module Pay
  module PaddleClassic
    class Charge < Pay::Charge
      store_accessor :data, :paddle_receipt_url

      def api_record
        find_payment
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      def refund!(amount_to_refund = nil)
        return unless payment_subscription
        amount_to_refund ||= amount

        payment = find_payment(is_paid: 1)
        raise Error, "Payment not found" unless payment

        # Refunds take the order ID (like 150932-28438776), which the payment only has in its receipt URL
        order_id = payment[:receipt_url].to_s[%r{/receipt/(\d+-#{payment[:id]})/}, 1]
        raise Error, "Order ID not found in the payment's receipt URL" unless order_id

        PaddleClassic.client.payments.refund(order_id: order_id, amount: amount_to_refund / 100.0)
        update(amount_refunded: amount_to_refund)
      rescue ::Paddle::Classic::Error => e
        raise Pay::PaddleClassic::Error, e
      end

      private

      # One-time charges aren't linked to a subscription, so fall back to the customer's current one
      def payment_subscription
        subscription || customer.subscription
      end

      # Paddle lists every payment of a subscription, so pick the one this charge was created from
      def find_payment(**filters)
        return unless payment_subscription

        payments = PaddleClassic.client.payments.list(subscription_id: payment_subscription.processor_id, **filters)
        payments.data.find { |payment| payment[:id].to_s == processor_id }
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_paddle_classic_charge, Pay::PaddleClassic::Charge
