module Pay
  class UserMailer < Pay.parent_mailer.constantize
    def receipt
      pay_charge = params[:pay_charge]

      if pay_charge.respond_to? :receipt
        attachments[pay_charge.receipt_filename] = pay_charge.receipt
        attachments[pay_charge.invoice_filename] = pay_charge.invoice if Pay.attach_invoice_to_receipt
      end

      mail mail_arguments
    end

    def refund
      mail mail_arguments
    end

    def subscription_renewing
      mail mail_arguments
    end

    def payment_action_required
      mail mail_arguments
    end

    def subscription_trial_will_end
      mail mail_arguments
    end

    def subscription_trial_ended
      mail mail_arguments
    end

    def payment_failed
      mail mail_arguments
    end

    private

    def refund_amount_with_currency
      charge = params[:pay_charge]
      return charge.amount_refunded_with_currency unless params[:refund_amount]

      Pay::Currency.format(params[:refund_amount], currency: charge.currency)
    end
    helper_method :refund_amount_with_currency

    def mail_arguments
      instance_exec(&Pay.mail_arguments)
    end
  end
end

ActiveSupport.run_load_hooks :pay_user_mailer, Pay::UserMailer
