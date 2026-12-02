module Pay
  module Webhooks
    class ProcessJob < ApplicationJob
      def perform(pay_webhook)
        pay_webhook.process!
      end
    end
  end
end

ActiveSupport.run_load_hooks :pay_webhooks_process_job, Pay::Webhooks::ProcessJob
