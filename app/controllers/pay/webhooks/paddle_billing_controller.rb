module Pay
  module Webhooks
    class PaddleBillingController < BaseController
      private

      def verified_event
        raise Pay::PaddleBilling::Error, "Unable to verify Paddle webhook signature" unless valid_signature?(request.headers["Paddle-Signature"])
        # Read the event from the bytes that were signed. params also holds the query string, which isn't signed
        JSON.parse(request.raw_post)
      end

      def event_type(event)
        event["event_type"]
      end

      # The header looks like "ts=1671552777;h1=eb4d0dc8..."
      def valid_signature?(signature)
        secret = Pay::PaddleBilling.signing_secret
        raise Pay::PaddleBilling::Error, "Cannot verify signature without a Paddle Billing signing secret" if secret.blank?

        parts = signature.to_s.split(";").filter_map { |part| part.split("=", 2) if part.include?("=") }.to_h
        ts, h1 = parts.values_at("ts", "h1")
        # ts is a Unix timestamp. Anything else could move the "ts:body" split point and change which bytes are parsed
        return false unless ts&.match?(/\A\d+\z/) && h1.present?

        hmac = OpenSSL::HMAC.hexdigest("sha256", secret, "#{ts}:#{request.raw_post}")
        ActiveSupport::SecurityUtils.secure_compare(hmac, h1)
      end
    end
  end
end
