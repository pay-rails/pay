module Pay
  module Webhooks
    # Verifies a processor's webhook request and queues the event for Pay::Webhooks::ProcessJob.
    #
    # Subclasses implement verified_event, which raises a Pay::Error when the signature doesn't
    # check out, and event_type. Processors whose parsed event can't be serialized override
    # event_payload; Stripe overrides queue? to skip test-mode events.
    class BaseController < ActionController::API
      rescue_from Pay::Error, with: :invalid_signature

      def create
        event = verified_event
        return head :ok unless queue?(event)

        type = event_type(event)
        return head :ok unless Pay::Webhooks.delegator.listening?("#{processor}.#{type}")

        record = Pay::Webhook.create!(processor: processor, event_type: type, event: event_payload(event))
        return head :ok if Pay::Webhooks::ProcessJob.perform_later(record)

        record.destroy!
        head :service_unavailable
      end

      private

      def queue?(event)
        true
      end

      def event_payload(event)
        event
      end

      # "stripe", "paddle_billing", and so on, from the controller name
      def processor
        controller_name
      end

      # The request params as a plain hash, for processors that sign the params themselves (Paddle Classic).
      # Processors that sign the raw body must parse request.raw_post instead, since params also holds the query string
      def verified_params
        params.except(:action, :controller).permit!.as_json
      end

      def invalid_signature
        head :bad_request
      end
    end
  end
end
