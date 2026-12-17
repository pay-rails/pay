# Configuring Pay

Pay comes with a lot of configuration out of the box for you, but you'll need to add your API tokens for your payment provider.

## Credentials

Pay automatically looks up credentials for each payment provider. We recommend storing them in the Rails credentials.

##### Rails Credentials

You'll need to add your API keys to your Rails credentials. You can do this by running:

```bash
rails credentials:edit --environment=development
```

They should be formatted like the following:

```yaml
stripe:
  private_key: xxxx
  public_key: yyyy
  webhook_receive_test_events: true
  signing_secret:
  - aaaa
  - bbbb
braintree:
  private_key: xxxx
  public_key: yyyy
  merchant_id: aaaa
  environment: sandbox
paddle_billing:
  client_token: aaaa
  api_key: yyyy
  signing_secret: pdl_ntfset...
  environment: sandbox
paddle_classic:
  vendor_id: xxxx
  vendor_auth_code: yyyy
  public_key_base64: MII...==
  environment: sandbox
lemon_squeezy:
  api_key: xxxx
  store_id: yyyy
  signing_secret: aaaa
```

You can also nest these credentials under the Rails environment if using a shared credentials file.

```yaml
development:
  stripe:
    private_key: xxxx
# ...
```

##### Environment Variables

Pay will also check environment variables for API keys:

* `STRIPE_PUBLIC_KEY`
* `STRIPE_PRIVATE_KEY`
* `STRIPE_SIGNING_SECRET`
* `STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS`
* `BRAINTREE_MERCHANT_ID`
* `BRAINTREE_PUBLIC_KEY`
* `BRAINTREE_PRIVATE_KEY`
* `BRAINTREE_ENVIRONMENT`
* `PADDLE_BILLING_API_KEY`
* `PADDLE_BILLING_CLIENT_TOKEN`
* `PADDLE_BILLING_SIGNING_SECRET`
* `PADDLE_BILLING_ENVIRONMENT`
* `PADDLE_CLASSIC_VENDOR_ID`
* `PADDLE_CLASSIC_VENDOR_AUTH_CODE`
* `PADDLE_CLASSIC_PUBLIC_KEY`
* `PADDLE_CLASSIC_PUBLIC_KEY_FILE`
* `PADDLE_CLASSIC_PUBLIC_KEY_BASE64`
* `PADDLE_CLASSIC_ENVIRONMENT`
* `LEMON_SQUEEZY_API_KEY`
* `LEMON_SQUEEZY_STORE_ID`
* `LEMON_SQUEEZY_SIGNING_SECRET`

> [!TIP]
>
> Are you using any of these payment processors for the very first time? Take a look at their respective configuration doc for generating these keys:
>
> - [Stripe](/docs/stripe/2_credentials.md)
> - [Paddle Billing](/docs/paddle_billing/1_overview.md#configuration)
> - [Paddle Classic](/docs/paddle_classic/1_overview.md#paddle-public-key)

#### STRIPE_WEBHOOK_RECEIVE_TEST_EVENTS (Default to TRUE)
As per the guidance from https://support.stripe.com/questions/connect-account-webhook-configurations: "When a connected account is linked solely in live mode to your platform, both live and test events are sent to your live Connect Webhook Endpoint." Therefore, you can set this to false if you wish to receive only live events in Production.

## Generators

If you want to modify the Stripe SCA template or any other views, you can copy over the view files using:

```bash
bin/rails generate pay:views
```

If you want to modify the email templates, you can copy over the view files using:

```bash
bin/rails generate pay:email_views
```

## Emails

Emails can be enabled/disabled as a whole by using the `send_emails` configuration option or independently by
using the `emails` configuration option as shown in the configuration section below (all emails are enabled by default).

When enabled, the following emails will be sent when:

- A payment action is required
- A payment failed
- A charge succeeded
- A charge was refunded
- A yearly subscription is about to renew
- A subscription trial is about to end
- A subscription trial has ended

## Configuration

Need to make some changes to how Pay is used? You can create an initializer `config/initializers/pay.rb`

```ruby
Pay.setup do |config|
  # For use in the receipt/refund/renewal mailers
  config.business_name = "Business Name"
  config.business_address = "1600 Pennsylvania Avenue NW"
  config.application_name = "My App"
  config.support_email = "Business Name <support@example.com>"

  config.default_product_name = "default"
  config.default_plan_name = "default"

  config.automount_routes = true
  config.routes_path = "/pay" # Only when automount_routes is true
  # All processors are enabled by default. If a processor is already implemented in your application, you can omit it from this list and the processor will not be set up through the Pay gem.
  config.enabled_processors = [:stripe, :braintree, :paddle_billing, :paddle_classic, :lemon_squeezy]

  # To disable all emails, set the following configuration option to false:
  config.send_emails = true

  # By default emails are sent via Pay::UserMailer which inherits from Pay::ApplicationMailer. Instead, you may wish to inherit from ApplicationMailer, or use a different mailer entirely.
  config.parent_mailer = "ApplicationMailer"
  config.mailer = "MyCustomPayMailer"
  # A subclass needs Pay's mailer_name to find Pay's templates and subject translations:
  #
  #   class MyCustomPayMailer < Pay::UserMailer
  #     self.mailer_name = "pay/user_mailer"
  #   end
  #
  # Or change Pay::UserMailer in place from an initializer:
  #
  #   ActiveSupport.on_load(:pay_user_mailer) { layout "billing" }

  # All emails can be configured independently as to whether to be sent or not. The values can be set to true, false or a custom lambda to set up more involved logic. The Pay defaults are show below and can be modified as needed.
  config.emails.payment_action_required = true
  config.emails.payment_failed = true
  config.emails.receipt = true
  config.emails.refund = true
  # This example for subscription_renewing only applies to Stripe, therefore we supply the second argument of price
  config.emails.subscription_renewing = ->(pay_subscription, price) {
    (price&.type == "recurring") && (price.recurring&.interval == "year")
  }
  config.emails.subscription_trial_will_end = true
  config.emails.subscription_trial_ended = true

  # The receipt email attaches the receipt PDF and the invoice PDF. Set this to false to leave the invoice out.
  config.attach_invoice_to_receipt = true

  # Customize who receives emails. Useful when adding additional recipients other than the Pay::Customer. This defaults to the pay customer's email address.
  # config.mail_to = -> { "#{params[:pay_customer].customer_name} <#{params[:pay_customer].email}>" }

  # Customize mail() arguments. By default, only includes { to: }. Useful when you want to add cc, bcc, customize the mail subject, etc.
  # config.mail_arguments = ->(mailer, params) {
  #   {
  #     to: Pay.mail_recipients.call(mailer, params)
  #   }
  # }
end
```

## Background jobs

Pay uses Active Job for the following work.

1. **Webhooks** – When a payment provider posts a webhook, Pay records the payload and enqueues `Pay::Webhooks::ProcessJob` to run the handlers. If jobs are not processed, charges, subscriptions, and other provider events will not update your application data.
2. **Customer sync** – If a user's email is updated, Pay enqueues `Pay::CustomerSyncJob` to sync the email with the payment processors they have set up.
3. **Stripe cancellation retries** – When you destroy a billable owner, Pay attempts to cancel each remaining Stripe subscription as soon as the deletion commits. If Stripe returns an error, Pay enqueues `Pay::Stripe::CancelSubscriptionJob` for that subscription. Use a queue adapter that supports delayed retries. After 10 failed job attempts, Active Job passes the error to your queue backend. Monitor failed jobs so you can resolve any outstanding cancellations.

Configure `config.active_job.queue_adapter` for your app. With adapters such as Sidekiq or Solid Queue, you must run a worker process (for example the `sidekiq` executable, or `bin/jobs` for Solid Queue) anywhere you need that work to run. With the `:inline` adapter, jobs run immediately in the same process and no worker is required, which is convenient for tests but unusual for production webhooks under load. [Active Job basics](https://guides.rubyonrails.org/active_job_basics.html#backends)

```ruby
# config/application.rb
config.active_job.queue_adapter = :sidekiq
```

Each job runs a load hook so an initializer can change its queue or retries without loading Active Job while the app boots.

```ruby
# config/initializers/pay.rb
ActiveSupport.on_load(:pay_webhooks_process_job) { queue_as :billing }
ActiveSupport.on_load(:pay_customer_sync_job) { queue_as :low }
ActiveSupport.on_load(:pay_stripe_cancel_subscription_job) { queue_as :billing }
```

## Ractors

Rails main has an experimental `Rails.application.ractorize!` that serves requests from Ruby 4.0 Ractors. Before Rails shares the application with Ractors it runs `Pay.make_shareable!`, which resolves the processor credentials, warms lazily built values and deep-freezes the whole configuration. Configuration can't change after that point.

A few things to know when you try it:

- Callable options such as `config.emails.subscription_renewing`, `config.send_emails`, `config.mail_to` and `Pay::Stripe.client_options` are re-created with `nil` as `self` so they can be shared. They can read constants and their arguments but can't capture local variables from the initializer.
- Each Ractor builds its own Paddle Classic client, because the client holds a connection that can't be shared.
- Rails can't mount an engine from `routes.append` once the engine's routes are frozen, so set `config.automount_routes = false` and add `mount Pay::Engine, at: "/pay", as: "pay"` to your `config/routes.rb`.
- The processor gems (stripe, braintree, paddle, lemonsqueezy) keep global state a Ractor can't read, and the braintree gem can't build a gateway in a Ractor at all yet, so `Pay.braintree_gateway` can't be used there either. API calls and webhook signature checks from a Ractor depend on those gems. Webhook processing itself runs in background jobs on the main Ractor and isn't affected.

## Next

See [Customers](3_customers.md)
