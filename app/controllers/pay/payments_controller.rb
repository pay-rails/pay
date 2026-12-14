module Pay
  class PaymentsController < ApplicationController
    layout "pay/application"

    # Payment confirmation is Stripe only, and the stripe gem may not be loaded
    before_action { head :not_found unless Pay::Stripe.enabled? }

    # Intents on a Stripe Connect account are linked with ?stripe_account=acct_123
    # The back link only follows a path or a same-host http(s) URL. url_from checks only the host, so the scheme check
    # keeps out javascript://same.host/%0a... (Pay's earlier CVE-2023-30614, which came back in 12.0.0)
    def show
      @payment = Payment.from_id(params[:id], stripe_account: params[:stripe_account].presence)
      back = url_from(params[:back])
      @redirect_to = (back if back&.match?(%r{\A(?:/|https?://)}i)) || root_path
    rescue Pay::Error => e
      redirect_to root_path, alert: e.message
    end
  end
end
