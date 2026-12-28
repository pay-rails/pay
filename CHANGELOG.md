ℹ️ For upgrade instructions, read the [UPGRADE guide](./UPGRADE.md)

### Unreleased

### 13.10.0

* Fix Paddle Billing `change_quantity` and `swap` removing add-ons from the subscription. Both now read the current items from Paddle, which is one extra API request, and send the other items back unchanged. Pass `items:` to `swap` to send your own list, for example to drop an add-on or to change its billing interval along with the plan's.
* Paddle Billing `swap` keeps the plan's quantity from Paddle instead of the one stored in the database, which may be out of date.
* Paddle Billing `sync` keeps following the subscription's current plan when Paddle lists an add-on first. If a webhook doesn't include that plan, it reads the current items from Paddle, so a late webhook can't make an add-on the plan.
* Paddle Billing add-on prices can be marked with `{"pay_addon": true}` in their custom data in Paddle, so Pay doesn't pick them as the subscription's plan when it has other items.
* Paddle Billing `resume` now works during the grace period of a canceled subscription, as it does for Stripe, Braintree and Lemon Squeezy. It removes the scheduled cancellation, and `resumable?` returns true until the subscription ends.
* Paddle Billing `resume` no longer changes a trial with a scheduled pause to `active`.
* Fix Paddle Classic `refund!` refunding the customer's latest payment instead of the charge's own payment.
* Fix Paddle Classic `refund!` failing with "The transaction can no longer be refunded". It sent the payment ID instead of the order ID Paddle expects.

### 13.9.5

* Destroying a billable owner now cancels Paddle Billing and Paddle Classic subscriptions that are paused or past due. Destroying a Paddle customer or subscription record directly also attempts to cancel them.
* Fix Paddle Classic `cancel` doing nothing on subscriptions that have an `ends_at` but are still running in Paddle, and raising an error on some paused subscriptions.
* Fix the Paddle Classic `subscription_updated` webhook leaving an `ends_at` on subscriptions after a trial converts or a pause ends.

### 13.9.4

* Fix canceled Paddle Billing subscriptions still reporting `paused?` and `resumable?` when they were paused before being canceled.
* Fix Paddle Classic `cancel_now!` doing nothing during the grace period. It now ends access immediately.
* Fix Paddle Classic `cancel_now!` not canceling subscriptions that have an `ends_at` but are still running in Paddle.
* Fix the Paddle Classic `subscription_cancelled` webhook restoring access after `cancel_now!`.

### 13.9.3

* Destroying a billable owner now cancels Braintree subscriptions that are past due or pending. Destroying a Braintree customer or subscription record directly also attempts to cancel them.

### 13.9.2

* Fix `cancel_now!` doing nothing on Braintree and fake processor subscriptions in their grace period. Deleting an owner now ends a Braintree subscription in its grace period immediately, as it already does for Stripe.
* Braintree `cancel` and `cancel_now!` raise `Pay::Braintree::Error` when Braintree rejects the cancellation instead of returning as if it had worked. This includes the cancellation of the old subscription when swapping between billing frequencies.
* Fix Paddle Billing subscriptions keeping an old `pause_resumes_at` after they resume or a scheduled resume is removed, and store the resume date of a scheduled pause.
* Fix Paddle Billing `cancel_now!` doing nothing when the subscription was already scheduled to cancel at the end of the period.

### 13.9.1

* Fix `Pay::Currency.format` adding a trailing decimal zero (e.g., `$19.990`) when formatting `BigDecimal` amounts such as Stripe invoice `unit_amount_decimal`.
* Fix `Pay::Charge#charged_to` raising `NoMethodError` on Venmo charges (and ignoring stored PayPal brand) due to local variable shadowing.
* Fix Braintree `add_payment_method` passing the spent nonce instead of the vaulted payment method token when updating active subscriptions, sync each updated subscription's local `payment_method_id`, include past due and pending subscriptions, raise `Pay::Braintree::Error` after attempting every subscription if any update fails, and skip updating subscriptions when `default: false`.
* Security: `set_payment_processor` and `add_payment_processor` now check `allow_fake` against the resolved processor class, so names such as `"FakeProcessor"` or `"fake_processors"` can no longer select the fake processor without `allow_fake: true`. They also store the canonical processor name (`"stripe"`, `"fake_processor"`) in `pay_customers.processor`, and ignore `type` and `processor` in the attributes they are given. `set_merchant_processor` gets the same checks and now requires `allow_fake: true` for the fake processor. (GHSA-5jp8-vh4h-fmx7)

### 13.9.0

* Upgrade to Stripe 22 (API version `2026-12-16.endive`). Update your Gemfile to `gem "stripe", "~> 22.0"`. Stripe 22 formats the request ID in error messages as `[req_xxx]` instead of `(Request req_xxx)`, and `Stripe::Webhook::Signature.verify_header` now rejects webhooks older than 5 minutes by default. Pay verifies webhooks with `Stripe::Webhook.construct_event`, which already did, so Pay's webhook handling is unchanged

### 13.8.3

* Stripe Checkout waits for a paid one-time session before syncing its charge. Pending and failed `charge.updated` events no longer create purchases.
* Stripe subscription `sync!` refreshes the cached Stripe subscription so payment retries use the latest invoice.
* Stripe plan swaps skip a redundant PaymentIntent lookup when the invoice is already paid.
* Concurrent Stripe payment method changes no longer leave multiple defaults in Pay. Selecting a default also clears any existing duplicates.
* Stripe receipts now wait for capture and show the captured amount. Pay listens for `charge.captured` and also handles manual captures through `payment_intent.succeeded`.
* Stripe and Braintree receipts can be retried when the mail queue rejects the delivery job.
* Stripe `refund!` without an amount refunds the remaining balance after a partial capture or refund.
* Stripe refund emails show each refund's amount and skip repeat notifications for the same refund.
* Webhook endpoints now return HTTP 503 when Active Job reports that it couldn't enqueue the event, so the payment provider can retry delivery.
* Stripe renewal reminders skip invoices without a scheduled payment attempt and ignore one-off or unpriced lines. If Stripe truncates the lines before the renewal price, Pay uses the subscription's saved price.

### 13.8.2

* Stripe charges now keep the expansions Pay needs when you pass custom `expand:` options. If Stripe returns a charge ID, Pay retrieves the existing charge.
* Stripe charges and payment retries now use the current default payment method even if the customer had a previous default cached.
* Destroying a billable owner now cancels Stripe subscriptions even when payment is past due, unpaid, incomplete, or paused. Pay attempts every cancellation and retries failed Stripe requests through Active Job.
* Destroying a Stripe customer or subscription record directly also attempts to cancel these subscriptions. This path has no background retry because the local record is removed.
* Changing a Stripe add-on's quantity now preserves the primary item's quantity when you swap plans. Save pending subscription changes before calling `change_quantity`.

### 13.8.1

* **Security:** Fix XSS through the `back` parameter on the Stripe payment confirmation page, present since 12.0.0. The "Go back" link only follows a path or a same-host http(s) URL (GHSA-8v9f-f2hq-pm8f)
* **Security:** Paddle Billing and Lemon Squeezy webhooks read the event from the signed request body. A signed body resent with a different event in the query string no longer processes that event, and Paddle Billing signatures need a numeric timestamp (GHSA-ff24-6758-c569). Webhook requests must send a JSON body, so app tests that stub `valid_signature?` and post a Hash need `as: :json`

### 13.8.0

* Add `Pay::Stripe.apply_payment_method_to_subscriptions` for apps where customers have one payment method, the Stripe customer's default, for all their subscriptions. See docs/stripe/1_overview.md
* Stripe `customer.updated` webhooks no longer retry past due subscriptions paid by sending invoices

### 13.7.0

* Fix `Pay::Env` and `Pay::Stripe.webhook_receive_test_events` so boolean `false` in Rails credentials is preserved instead of evaluating to `true`
* `Pay::Stripe::Charge#stripe_object` now constructs objects via `Pay::Stripe.construct_from`, preserving `client_options` API keys and Connect `stripe_account` when paging sub-resources
* `Pay::Stripe::Subscription#swap` and `Pay::Stripe::Customer#subscribe` now merge caller-supplied `:expand` options with Pay's required expands instead of overwriting them, and `swap` syncs the local subscription before raising `Pay::ActionRequired`
* `Pay::Stripe::Subscription.sync` now sets `pause_starts_at` on the initial sync of a subscription already paused with `void`, and `Subscription#resume` clears `cancel_at_period_end` as well when resuming a subscription that is both void-paused and scheduled to cancel
* Avoid a duplicate Stripe customer lookup when `customer.updated` webhooks sync the default payment method
* Guard `Pay::Receipts#pdf_line_items` against `nil` line pricing and unmatched discounts on Stripe invoices
* Fix the SCA payment confirmation page to handle `requires_action` intents with `stripe.handleNextAction({clientSecret})` instead of calling `confirmPayment`/`confirmSetup` without Elements, remove the unused cardholder name input left over from Card Element, and pin the CDN Tailwind and Stimulus assets with Subresource Integrity hashes
* `Pay::Stripe::Customer#api_record` no longer acquires a database row lock or reloads the record when `processor_id` is already set, avoiding holding DB locks across Stripe HTTP calls on reads
* `Pay::Stripe.sync_checkout_session` now retries `InvalidRequestError` raised inside `Subscription.sync` and `Charge.sync` (which wrap Stripe errors in `Pay::Stripe::Error`) and fixes the off-by-one retry count
* `Pay::Stripe.sync_checkout_session` wraps other `Stripe::StripeError` exceptions in `Pay::Stripe::Error`
* `Pay::Stripe.sync_checkout_session` now supports `setup` mode sessions and accepts `customer:` for `Pay::Stripe.client_options`
* Deprecate `Pay::Subscription#swap_and_invoice` in favor of `swap` (which already invoices prorations on Stripe via `proration_behavior: "always_invoice"`) and stop creating a redundant empty manual invoice
* `Pay::Stripe::Customer#sync_subscriptions` now returns `[]` when `processor_id` is blank (instead of listing all subscriptions on the Stripe account) and paginates through all pages with `auto_paging_each`
* Stripe `checkout.session.completed` webhooks no longer overwrite an existing Stripe customer's `processor_id` when a `client_reference_id` points to an owner that already has a different Stripe customer
* Fix duplicate `pay.line_items.total` locale key so Stripe PDF receipts label the pre-tax total with `pay.line_items.total_excluding_tax`. If you maintain custom locale files, add `pay.line_items.total_excluding_tax`
* `Pay::Stripe::Subscription#pay_open_invoices` (used by `retry_past_due_subscriptions!` and `customer.updated` webhooks) now pays open invoices via `invoices.pay(off_session: true)` instead of confirming PaymentIntents directly, so Stripe handles payment method selection and emits `invoice.payment_action_required` when 3DS is needed
* `Pay::Stripe::Charge#refund!` now reads `amount_refunded` from the expanded charge returned by Stripe instead of incrementing the in-memory value (avoiding double-counting when racing `charge.refunded` webhooks) and preserves caller-supplied `lines:` on credit notes

### 13.6.0

* Stripe `customer.updated` webhooks retry the open invoices of past due subscriptions when the customer sets a new default payment method, instead of waiting for Stripe's next scheduled retry. Subscriptions with their own payment method are skipped. Apps that call `retry_past_due_subscriptions!` after updating a payment method can drop that call

### 13.5.0

* `Pay::Webhooks::ProcessJob` and `Pay::CustomerSyncJob` run `:pay_webhooks_process_job` and `:pay_customer_sync_job` load hooks, so an initializer can set their queue or retries with `ActiveSupport.on_load` without loading Active Job while the app boots

### 13.4.5

* Stripe `charge.succeeded` and Braintree `subscription_charged_successfully` webhooks send a charge's receipt once, even when the webhook is delivered more than once. `Pay::Charge#send_receipt` stores `receipt_sent_at` in the charge's `data`

### 13.4.4

* Paddle Billing and Lemon Squeezy `swap` raise `Pay::PaddleBilling::Error` and `Pay::LemonSqueezy::Error` instead of the raw gem errors, like their other subscription methods #1321
* Lemon Squeezy subscriptions stay `active` until `ends_at` after they are cancelled, so `active?`, `Pay::Subscription.active` and `subscribed?` remain true for the paid period, as with Stripe and Paddle. `cancel` now stores the same status as syncing instead of Lemon Squeezy's `cancelled` #1318

### 13.4.3

* Payment confirmation page returns a 404 when Stripe isn't enabled, instead of raising `NameError: uninitialized constant Stripe` in apps without the stripe gem
* Deprecate Lemon Squeezy. Lemon Squeezy has closed new sign-ups and [stops processing payments on March 31, 2027](https://www.lemonsqueezy.com/blog/saying-goodbye-to-lemon-squeezy), and Pay 14 will remove it. Follow Lemon Squeezy's [migration guide](https://docs.lemonsqueezy.com/migration) to move to another provider. Apps with Lemon Squeezy enabled see a deprecation warning at boot

### 13.4.2

* Stripe subscription sync clears `payment_method_id` when the subscription no longer has a default payment method #1316

### 13.4.1

* Fix `NameError: uninitialized constant Braintree` when eager loading an app without the braintree gem

### 13.4.0

* Add `refund!` for Paddle Billing charges. Paddle approves refunds before they're recorded in `amount_refunded`, so `refund!` returns the pending `Paddle::Adjustment`. Pass `reason:` to describe the refund. Partial refunds need a transaction with one line item
* Braintree `refund!` voids transactions that haven't settled yet, since Braintree only refunds settled transactions. A void cancels the whole payment, so a partial refund of an unsettled transaction raises `Pay::Braintree::Error`
* Braintree `Charge#api_record` raises `Pay::Braintree::Error` when the lookup fails, instead of a `NameError`

### 13.3.0

* Paddle Billing charges record approved refunds in `amount_refunded`. Syncing a charge reads the refund total from Paddle, and the `adjustment.created` and `adjustment.updated` webhooks re-sync it when a refund is approved. Enable both events on your Paddle notification destination
* Braintree `refund!` adds each partial refund to `amount_refunded` instead of replacing it, so refunding $5 and then $3 records $8. Calling it without an amount refunds what's left
* Braintree `refund!` raises `Pay::Braintree::Error` when Braintree rejects the refund, such as for a transaction that hasn't settled. It used to record the refund anyway

### 13.2.0

* Braintree amounts use the currency's subunit instead of assuming cents, so ¥1,000 is stored as 1000 instead of 100000. Pass `currency:` to Braintree `charge` when your merchant account isn't in a two-decimal currency. Existing Braintree charges in zero-decimal currencies need updating; see the [UPGRADE guide](./UPGRADE.md#pay-132)

### 13.1.0

* Deprecate Paddle Classic. Pay 14 will remove it. Paddle has a [migration path to Paddle Billing](https://developer.paddle.com/migrate/paddle-classic/), and Pay supports Paddle Billing as the `paddle_billing` processor. Apps with Paddle Classic credentials configured see a deprecation warning at boot
* Paddle Classic and Braintree amounts no longer lose a cent when converted to cents, so 19.99 is stored as 1999 instead of 1998
* Braintree service fees are stored in cents in `application_fee_amount`. They were stored in dollars, so a $1.50 fee was saved as 1
* Paddle Classic refunds send the amount in dollars. `refund!` sent cents, so a refund of a $1.19 charge asked Paddle for $119

### 13.0.1

* Stripe `swap` starts a new billing cycle today when the new price has a different interval, like monthly to yearly. Subscriptions in Stripe's flexible billing mode (the default since API version `2025-09-30.clover`) otherwise keep their billing cycle anchor, so the first year ends on the old monthly billing date and the customer is charged for a partial year. Pass `billing_cycle_anchor: "unchanged"` to keep the anchor on flexible subscriptions. Swaps during a trial are unchanged

### 13.0.0

* Drop Rails 7.0 support. Pay now requires Rails 7.1 or higher
* Skip deleted Pay::Customers when syncing customer details
* Enqueue customer sync jobs in bulk with `ActiveJob.perform_all_later`
* Rename `enqeue_customer_sync_job` callback to `enqueue_customer_sync_job`. Update any `skip_callback` calls that reference the old name
* Pay makes Stripe API requests through a `Stripe::StripeClient` (`Pay::Stripe.client`) instead of stripe-ruby's legacy class methods like `Stripe::Customer.retrieve`, which Stripe plans to deprecate. Apps that use more than one Stripe account can set `Pay::Stripe.client_options` to choose the API key and other client options; it's called with the `Pay::Customer` the request is for, when Pay knows it. The Stripe sync methods (`Pay::Stripe::Charge.sync`, `Pay::Stripe::Subscription.sync`, `Pay::Stripe::PaymentMethod.sync` and the `sync_payment_intent`/`sync_setup_intent` helpers) and `Pay::Payment.from_id` accept an optional `customer:` for this. If your tests stub Stripe class methods for calls Pay makes, stub the service classes instead. See the [UPGRADE guide](./UPGRADE.md#pay-130).
* Stripe objects Pay rebuilds from its database or a webhook (`subscription.stripe_object`, the invoice on a charge's receipt, and webhook events) keep the Connect account and the `client_options` API key. Paging through their lists, like a receipt's invoice lines, used to go to the platform account
* Stripe webhooks pass the `Pay::Customer` from the event to `Pay::Stripe.client_options`, so apps with more than one Stripe account use the right API key for customers Pay knows

### 12.5.0

* Upgrade to Stripe 21 (API version `2026-10-28.endive`). Update your Gemfile to `gem "stripe", "~> 21.0"`. Stripe 21 no longer keeps API keys in Marshal or YAML dumps of Stripe objects, so if your app caches or serializes them that way, call `reattach_api_key` on the restored object before making requests with it. Pay stores Stripe objects as JSON and isn't affected

### 12.4.0

* The receipt email now attaches the invoice PDF alongside the receipt PDF. Set `config.attach_invoice_to_receipt = false` to keep sending the receipt PDF alone
* `Pay::UserMailer` runs a `:pay_user_mailer` load hook, so an initializer can customize it with `ActiveSupport.on_load(:pay_user_mailer)`. The configuration docs now show how to subclass it with `config.mailer` without losing Pay's templates and subjects
* Pay's configuration, credentials and constants can be read from a Ractor. `Pay.make_shareable!` freezes them, and Rails main runs it from its `before_ractorize` hook when an app calls the experimental `Rails.application.ractorize!`. See the Ractors section of the configuration docs for what to expect. The `pay_customer` options are stored with `class_attribute` instead of `cattr_accessor`. Pay now requires Ruby 3.0 or newer
* The processor scopes and predicates (`Pay::Charge.stripe`, `charge.stripe?`, and the same on `Pay::Customer` and `Pay::Subscription`) no longer stop Rails' experimental `Rails.application.ractorize!` from booting, and the predicates can be called from a Ractor. Other Pay methods and configuration still can't be used from a Ractor. Rails also can't mount an engine from `routes.append` after `ractorize!` has frozen the engine's routes, so set `config.automount_routes = false` and add `mount Pay::Engine, at: "/pay", as: "pay"` to your routes

### 12.3.0

* Upgrade to Stripe 20 (API version `2026-09-30.endive`). Update your Gemfile to `gem "stripe", "~> 20.0"`. Stripe 20 removes `payment_method_types` from Checkout Session, PaymentIntent and SetupIntent creation, so if you pass it to `checkout`, `charge`, `authorize` or `create_setup_intent`, rename it to `allowed_payment_method_types`. `terminal_charge` now sends `allowed_payment_method_types` for you
* `swap(billing_cycle_anchor: "now")` keeps working on Stripe 20, which expects `billing_cycle_anchor: {type: "now"}` on subscription updates. Pay converts the string form for you
* Paddle Billing and Paddle Classic now require the paddle gem 3.x, which requires Ruby 3.3+. Update your Gemfile to `gem "paddle", "~> 3.0"`. If your app calls the paddle gem directly, see its [3.0 breaking changes](https://github.com/deanpcmad/paddle/blob/main/CHANGELOG.md). Paddle 3 no longer installs `ostruct`; if your app or another gem (such as braintree) relies on it, add `gem "ostruct"` to your Gemfile
* Paddle Billing and Paddle Classic API errors are now raised as `Pay::PaddleBilling::Error` and `Pay::PaddleClassic::Error`, as the docs promise. Pay rescued `Paddle::Error`, which the paddle gem doesn't raise for API failures, so the gem's own errors were let through

### 12.2.0

* Fix the SCA confirmation page for SetupIntents. It raised on the missing `amount` and confirmed with `confirmPayment`; it now uses `stripe.confirmSetup` with setup-specific copy. If you translate Pay's `pay.*` keys into other languages, add the new `pay.setup_intent.*` keys from `config/locales/en.yml` to your locale files
* Stripe subscriptions with a `paused` status, which Stripe sets when a trial ends without a payment method, now answer `paused?` and `resumable?` as true. `resume` calls Stripe's resume endpoint for them, which bills the customer immediately, instead of raising `Pay::Error`. If that payment needs a payment method or authentication, the subscription stays paused and `resume` raises `Pay::InvalidPaymentMethod` or `Pay::ActionRequired`
* Paddle Billing subscriptions with a scheduled pause stay `active?` until the pause starts. `pause` no longer sets the status to `paused` right away, and `paused?` is true whenever a pause is scheduled or in effect, so a pause synced from Paddle can be resumed. `cancel` during a scheduled pause removes the pause and cancels at the end of the period, where Paddle previously rejected it or Pay cancelled immediately

### 12.1.1

* **Security:** Paddle Billing and Lemon Squeezy webhooks now reject every request with a 400 when no signing secret is configured. In 12.0.0 and 12.1.0 a missing or blank secret was used as an empty HMAC key, so anyone could forge webhook events (GHSA-5p37-w3f3-55pm, GHSA-6mr3-672j-v5hf)

### 12.1.0

* Support receipts 3.0, which replaces Prawn with a pure Ruby PDF generator and adds Unicode support by default

### 12.0.0

#### Breaking changes

See the [UPGRADE guide](./UPGRADE.md#pay-120) for each of these.

* Removed public methods that Pay never called and never documented: `Pay::Subscription#skip_trial`, `#has_trial?`, `Pay::Subscription::STATUSES`, `Pay::Customer.not_fake_processor`, `Pay::PaymentMethod.pay_processor_for`, `Pay::Currency#subunit?`, `Pay::Receipts#filename`, `Pay::Payment#payment_intent?`, `#setup_intent?` and `#cancelled?`, `Pay::LemonSqueezy.owner_from_passthrough`, and the empty `retry_failed_payment` on Paddle Billing and Paddle Classic subscriptions
* Operations a processor cannot perform raise `Pay::NotSupportedError`, a subclass of `Pay::Error`: Lemon Squeezy `charge` and `cancel_now!` (previously `Pay::Error`), Paddle Billing and Paddle Classic `subscribe` (previously returned nil silently), and Braintree `pause` and `change_quantity` and Paddle Classic `change_quantity` (previously `NotImplementedError`)
* Every Stripe method that calls the API now raises `Pay::Stripe::Error` on a Stripe failure, as the docs promise. Previously 20 of them (`checkout`, `billing_portal`, `pause`, `invoice!`, the `sync` methods, `Pay::Payment.from_id`, and others) let the raw `Stripe::StripeError` through
* Lemon Squeezy subscriptions now sync `on_trial` as `trialing` and `cancelled` as `canceled`, so they answer `active?` correctly, and store the pause end in `pause_resumes_at` instead of `pause_starts_at`. `resume` unpauses paused subscriptions instead of uncancelling them. Existing rows need a one-time update
* `Pay::LemonSqueezy::Charge` no longer overrides ActiveRecord `save` with an API fetch; `Pay::LemonSqueezy::Charge.sync("order:123")` and `sync!` now work like the other processors
* Removed the `processor_id` uniqueness validations from `Pay::Customer`, `Pay::Charge`, `Pay::Subscription`, and `Pay::PaymentMethod`. The unique indexes have enforced this since Pay 3; a duplicate now raises `ActiveRecord::RecordNotUnique` instead of `RecordInvalid`
* `retry_past_due_subscriptions!` moved from `Pay::Customer` to `Pay::Stripe::Customer`; it relies on `pay_open_invoices`, which only Stripe supports
* Webhook controllers share `Pay::Webhooks::BaseController`; each processor now only implements `verified_event` and `event_type`. The no-op `Pay::Braintree::Webhooks::SubscriptionChargedUnsuccessfully` handler is removed

#### Deprecations

* `Pay::Stripe::Subscription.sync_from_checkout_session` is deprecated in favor of `Pay::Stripe.sync_checkout_session`, and `Pay::PaddleBilling::Subscription.sync_from_transaction` in favor of `Pay::PaddleBilling.sync_transaction`. Both will be removed in Pay 13

#### Fixes

* Fix `Pay::Customer#has_incomplete_payment?`, which combined the `active` and `incomplete` scopes and could never return true
* Fix `Pay::Merchant#onboarding_complete?` raising `KeyError` when `data` holds other keys
* `Pay::PaddleBilling::Error`, `Pay::PaddleClassic::Error`, and `Pay::LemonSqueezy::Error` no longer raise from `#message` when raised with a string
* Fix canceled Paddle Billing and Lemon Squeezy subscriptions not removing the customer's payment methods (the lookup compared the processor's customer ID to Pay's integer foreign key)
* Fix `Pay::Stripe::Subscription#retry_failed_payment` and `Pay::Stripe::PaymentMethod#detach` sending the Connect account as a request parameter instead of a request option
* `Pay::Stripe::Subscription#swap(prorate: false)` no longer forwards the removed `prorate` parameter to Stripe
* `Pay.mailer` is resolved on every call instead of memoizing the class, so code reloading in development no longer leaves it pointing at a stale mailer
* A malformed `Paddle-Signature` header and a missing Lemon Squeezy signing secret respond 400 instead of raising

#### Improvements

* `Charge.sync`, `Subscription.sync`, and `PaymentMethod.sync` on every processor share one retry and customer lookup via `Pay::Sync`. A retry now re-reads the object from the processor when the caller didn't pass one in (previously it reused the first read), all processors use the same growing delay, and Paddle Classic and Lemon Squeezy gained the retry. The internal `try:` keyword and the debug log lines for a missing customer are removed
* Braintree subscription webhooks share one `Pay::Braintree::Webhooks::Subscription` handler; the named handler classes remain as subclasses
* The Stripe SCA confirmation page passes the publishable key, Connect account, and messages to its Stimulus controller as values, so the script contains no ERB and a translation with a quote can't break it. The `back` parameter is validated with Rails' `url_from`, which keeps a same-site query string and no longer raises on a malformed value. Regenerate the view with `rails g pay:views` if you have customized it
* Documented `checkout_charge`, `customer_session`, and `preview_invoice` for Stripe

### 11.8.0

* Fix `Pay::Stripe::Subscription#pay_open_invoices` and `#latest_payment`, which relied on the removed `Invoice#payment_intent` attribute. They now look up the PaymentIntent through the invoice's `payments`.
* Fix retry delay in `Pay::Stripe.sync_checkout_session`, `Pay::Stripe::Charge.sync`, and `Pay::Stripe::PaymentMethod.sync`. The delay was `0.15**try`, which shrinks on every attempt, so the checkout session retries waited well under a second in total. It now grows with each attempt.
* Fix `checkout.session.completed` webhook clearing an owner's `processor_id` when the session has no Stripe customer, and pass the Connect account from the event when associating the owner
* `invoice.updated` webhook no longer raises when the subscription has no `latest_invoice`, and handles a bare invoice ID
* `Pay::Stripe::Subscription#resume` stores the status Stripe returns instead of always `active`
* `Pay::Stripe::Subscription#retry_failed_payment` raises a `Pay::Stripe::Error` when there is no default payment method to retry with
* `Pay::Stripe::Subscription#change_quantity` always updates the SubscriptionItem. The fallback that sent a top-level `quantity` to the subscription was unreachable and is no longer accepted by the Stripe API
* `Pay::Stripe::Merchant#login_link` passes its options through to Stripe
* Pass the Stripe Connect `stripe_account` through every Stripe request. `Pay::Stripe::Charge.sync`, `Pay::Stripe::Subscription.sync`, and `Pay::Stripe::PaymentMethod.sync` default it from the `Pay::Customer`, `Pay::Payment.from_id` accepts a `stripe_account:` keyword, and `Customer#charge`, `#subscribe`, `#sync_subscriptions`, `#create_meter_event`, `Subscription#swap`, `Charge#capture`, and the `invoice.payment_action_required` webhook no longer fall back to the platform account
* SCA confirmation page supports Stripe Connect: `/pay/payments/:id?stripe_account=acct_123` looks up the PaymentIntent on the connected account and initializes Stripe.js with `stripeAccount`. `Pay::Payment#stripe_account` exposes the account for building the link, and the `payment_action_required` email includes it

See the [UPGRADE guide](./UPGRADE.md#pay-118) if you use Stripe Connect and have copied the payment confirmation view into your app.

### 11.7.2

* `Pay::Customer#subscription` now prefers an active or paused subscription over a newer canceled one, falling back to the most recently created subscription when none are active

### 11.7.1

* Preserve existing Stripe api key if already set when Pay initializes #1248
* Lazy load `Receipts` module for `Pay::Charge` #1247

### 11.7.0

* Add support for Stripe Organization API keys: optional `context` credential (or `STRIPE_CONTEXT`) sets `Stripe-Context` so a single `sk_org_...` key can serve as `private_key`

### 11.6.2

* Use secure compare for Paddle Billing webhook verification
* Add Stripe `payment_method.automatically_updated` webhook

### 11.6.1

* Require MFA to publish

### 11.6.0

* Add `invoice.updated` webhook listener for Stripe to keep latest subscription invoice in sync #1220

### 11.5.0

* Stripe v19 #1222

### 11.4.3

* Remove forgery protection check for Stripe controller

### 11.4.2

* Use `ActionController::API` as base for webhooks. This removes the need to skip forgery protection and improves performance.
* Use `inheritance_column` instead of hardcoded `type` column in case users modify migrations
* Use `attr_reader :support_email` since we define a customer setter
* Use `skip_forgery_protection` to be more compatible with Rails 8.2+

### 11.4.1

* Automatically sync Stripe charge if `object` is nil to ease upgrading.

### 11.4.0

* Stripe v18 #1209
* Fix `Pay::PaymentMethod.make_default! #1207

### 11.3.1

* Sync `Invoice` discount sources so they can be rendered in receipts without additional API calls
  See: https://docs.stripe.com/changelog/clover/2025-09-30/add-discount-source-property?changelog-sdk=ruby#impact

  You may need to re-sync Stripe charges to have the latest copy after this update.

  ```ruby
  Pay::Stripe::Charge.find_each { it.sync! }
  ```

### 11.3.0

* Stripe v17 #1202
* Fix payment method syncing when customer is deleted #1201

### 11.2.3

* Include `stripe_account` in `set_payment_processor` and `add_payment_processor` queries #1198

### 11.2.2

* Fix Stripe `subscriptions.renewing` webhook to use the correct account when retrieving the price

### 11.2.1

* Replace `owner` association with `delegate` since `has_one :through` doesn't work with polymorphic belongs_to without a `source_type`

### 11.2.0

* Add `has_one :owner, through: :customer` assocation to `Pay::Charge`, `Pay::Subscription` and `Pay::PaymentMethod` for convenience.

### 11.1.3

* Fix Stripe `Charge#refund!` to allow no arguments and default to refunding the full amount.

### 11.1.2

* Fix Stripe InvoicePayment syncing for old Charges without `payment_intent` attribute #1183

### 11.1.1

* Add `retry` to `Pay::Stripe.sync_checkout_session`
  Subscriptions aren't instantly attached to a Checkout Session, so this retry gives a chance for completion.
  This helps build a more seamless experience when redirecting after a successful checkout so the next page knows the user has subscribed successfully.

### 11.1.0

* Add text parts to emails

### 11.0.1

* Fix release

### 11.0.0

* [Breaking] Renames `pay_customer` associations for `charges` and `subscriptions` to prevent conflicts
  To upgrade, add the `pay_` prefix when referencing associations.

  ```ruby
  @user.pay_subscriptions
  @user.pay_charges
  ```

* `on_trial?` and `trial_ended?` now consider if a `Pay::Subscription` was canceled. #1172
* Stripe `cancel_now!` no longer sets `trial_ends_at` when there was no trial #1172
* Stripe `cancel` and `cancel_now!` set values from the API response to match the values when syncing via webhooks. #1172
* Stripe `Subscription#sync` now sets `trial_ends_at` to `nil` if the API response is also nil. #1172
  Previously, it would leave the value unmodified in the database but this ensures the value is always in sync with the Stripe API.
* Braintree subscriptions that `cancel_now!` now consider their trial ended immediately to match.

### 10.1.5

* Fix Stripe payment controller rescue

### 10.1.4

* Stripe `payment_action_required` webhooks now have to retrieve the InvoicePayments to send the email

### 10.1.3

* Handle Stripe errors if invalid payment intent ID is used for /payments
* Allow nil with delegate to Stripe Charge object

## 10.1.2

* Add `charge.updated` webhook for Stripe Charges
  When `charge.succeeded` fires, the associated `balance_transaction` isn't always present. Adding this webhooks allows us to be notified when the balance_transaction is set.
* Makes `Pay::FakeProcessor::Customer.subscribe` a bit more compatible with other payment processors by ignoring all attributes that aren't database columns. #1155

### 10.1.1

* Replace `pay_customer.upcoming_invoice` with `pay_customer.preview_invoice`
* Support options to `pay_customer.preview_invoice()` to

### 10.1.0

* Expand `payment_intent` and `refunds.data.balance_transaction` for `Stripe::Charge`
* Expand `schedule` for `Stripe::Subscription`

### 10.0.4

* Update Stripe `invoice.payment_failed` and `invoice.payment_action_required` events

### 10.0.3

* Update `invoice.upcoming` Stripe webhook for new JSON format

### 10.0.2

* Fix receipts for non-Stripe processors

### 10.0.1

* Fix Stripe Invoice line item amount on receipts and invoices

### 10.0.0

* [Breaking] Stripe version upgrade including breaking changes. See https://docs.stripe.com/changelog#2025-03-31.basil
  Requires `stripe` gem `~> 15`
* [Breaking] Stripe `Pay::Customer#upcoming_invoice` has been renamed to `Pay::Customer#preview_invoice`
* [Breaking] Moved Stripe charge attributes to `pay_charge.stripe_invoice` to simplify integrations and provide access to more data

  This requires re-syncing Pay charges and subscriptions to update the cached data. Receipts and invoices expect to be able to access these details in the new format.
  We recommend syncing records either in task after deployment or before the data is displayed in a request.

* [Breaking] Removed `pay_subscription.prorate` virtual attribute. Pass proration options directly to actions instead.
* [Breaking] Drops Rails 6.1 support

### 9.0.1

* Fix Stripe Charge `balance_transaction` syncing

### 9.0.0

* [Breaking] Remove default `type` for Stripe Merchant Account creation
* Refactor `Pay.sync(params)` into a Hash for easily extending

```ruby
Pay::SYNC_HANDLERS[:foo] = ->(id) { Pay::Foo.sync_checkout(id) }
# Pay.sync(params) calls lambda if params[:foo] is present
```

* Add `balance_transaction` to Stripe Charges for accessing conversion rates
* Skip subscription renewing webhook for Stripe subscriptions that are set to `send_invoice`

### 8.3.0

* Ignore Stripe `payment_failed` and `payment_action_required` webhooks on `incomplete` subscriptions as these are already handled by the JavaScript in-browser. #1121
* Add `FakeProcessor::Subscription#sync` #1120

### 8.2.2

* Compatibility with frozen string literals

### 8.2.1

* Add `meta` to LemonSqueezy webhook objects. LemonSqueezy does not store metadata and they're only temporarily accessible via the webhook meta.

### 8.2.0

* FakeProcessor subscriptions can be marked as nonresumable. This is helpful for giving users a limited subscription.

```ruby
pay_customer.subscribe(ends_at: 1.year.from_now, data: {resumable: false})
```

### 8.1.3

* Raise `Pay::Error` instead of `StandardError` consistently

### 8.1.2

* Allow proration mode argument for Paddle Billing subscriptions
* Fix Lemon Squeezy sync subscription
* Fix typo in Paddle Billing customer `api_record`

### 8.1.1

* Fix `retry_failed_payment` for Stripe subscriptions #1084

### 8.1.0

* Stripe v13
* Remove OpenStruct dependency

### 8.0.0

* [Breaking] Remove `pay_customer.payment_method_token` virtual attribute. Use `@pay_customer.update_payment_method(token)` instead.
* [Breaking] Rename `customer` to `api_record`
* [Breaking] Rename `update_customer!` to `update_api_record`
* [Breaking] Rename `Pay::PaymentMethod#type` to `Pay::PaymentMethod#payment_method_type`
* [Breaking] Remove Stripe `checkout_button` partial. Use the Checkout Session `url` directly in a link or server-side redirect.
* Add Lemon Squeezy support
  Supports one-time payments and subscriptions
* Add `Pay.sync(params)` for automatically syncing Stripe Checkout Sessions and Paddle Billing transactions.
* Lock Pay::Customer record when creating or updating Stripe customer to handle race conditions. #1027
* LemonSqueezy & Paddle Billing will now find Customers by email since they do not allow duplicates. #1043
* Add `Pay::Stripe::Customer#customer_session` for creating pricing tables, etc

### 7.3.0

* Stripe v12
* Accept Stripe Connect live and test webhooks in production #1001
* Only sync Stripe Checkout Session charge if it exists

### 7.2.1

* Use empty string to resume / unpause Stripe subscriptions. #992

### 7.2.0

* Add devcontainer for easier development #988
* Stripe 11.x #980
* Update Paddle billing payment method sync #946
* Improve compatibility for fake processor charge with other payment processors by ignoring any non-attribute params. #965

### 7.1.1

* Update `trial_ends_at` when Paddle Billing & Classic subscriptions change to `active` or `past_due` [#936](https://github.com/pay-rails/pay/pull/936)

### 7.1.0

* Add `pay_amount_to_currency` view helper

### 7.0.0

* [Breaking] Rails secrets are no longer supported. Please use Rails credentials or environment variables.
* [Breaking] Stripe now syncs the `default_payment_method` association to Pay::Subscriptions

    ```bash
    rails g migration AddPaymentMethodToPaySubscriptions payment_method_id
    ```

* [Breaking] Paddle Classic is now `paddle_classic` and Paddle Billing is `paddle_billing`.

    To migrate, existing Paddle customers should be updated to `paddle_classic`
    ```ruby
    Pay::Customer.where(processor: :paddle).update_all(processor: :paddle_classic)
    ```

    Rename webhooks for `paddle.*` to `paddle_classic.*`

* [Breaking] `stripe_account` has been moved from the `data:json` column to a dedicated column

    To migrate, create a migration to add the stripe_account column.
    ```ruby
    add_column :pay_customers, :stripe_account, :string
    add_column :pay_subscriptions, :stripe_account, :string
    add_column :pay_payment_methods, :stripe_account, :string
    add_column :pay_charges, :stripe_account, :string
    ```

    Then copy the data over to the column:

    ```ruby
    Pay::Customer.find_each{ |c| c.update(stripe_account: c.data&.dig("stripe_account")) }
    Pay::Subscription.find_each{ |c| c.update(stripe_account: c.data&.dig("stripe_account")) }
    Pay::PaymentMethod.find_each{ |c| c.update(stripe_account: c.data&.dig("stripe_account")) }
    Pay::Charge.find_each{ |c| c.update(stripe_account: c.data&.dig("stripe_account")) }
    ```

* [Breaking] Subscriptions with `status: :canceled` and `ends_at: future` are now considered canceled. Previously, these were considered active to accomodate canceling a Braintree subscription during trial (and allowing the user to continue using until the end of the trial).
* [Breaking] Subscriptions with `status: :past_due` will be canceled immediately when `cancel` is called.
* Updated Stripe Payment confirmation page to use PaymentElement instead of CardElement

### 6.8.1

* [Stripe] Skip sync if object is not attached to a customer. Fixes #842

### 6.8.0

* Update to Stripe `2023-08-16` API version
* [Stripe] Add `pay_customer.create_payment_intent` for creating payment intents without immediate confirmation
* [Stripe] Add `pay_customer.terminal_charge` for creating Stripe Terminal payments

### 6.7.2

* Allow configurable Stripe API version
* Only include success_url and cancel_url for checkout when not embedded mode

### 6.7.1

* Fix payments#show redirect_to not falling back to root_path properly

### 6.7.0

* Add `currency` and `invoice_credit_balance` to Stripe Pay::Customer #825 - @nachiket87
* Safely handle Rails 7.2's removal of secrets. #834 @heliocola

### 6.6.1

* Fix Paddle PayPal payment method details not recording

### 6.6.0

* Add `Pay::Stripe.to_client_reference_id(User.first)` method to generate client_reference_id for use with Stripe's CheckoutSession, Pricing Tables, etc #823
  Unfortunately with the `client_reference_id` requirements, we cannot use Signed GlobalIDs and have to implement our own IDs and validation. If Stripe relaxes their requirements in the future, we could replace this implementation with SGIDs.
* Skip Stripe `customer.deleted` webhook processing if customer is not in the database. #818
* Refactor `on_grace_period?` to be implemented separately by each payment processor
* Add default value of `nil` to the token param of `Pay::Paddle::Billable#add_payment_method`
* Fix `Pay::Paddle::Billable#add_payment_method`. Pass `pay_customer: pay_customer` as keyword arg / value to `sync` call inside `Pay::Paddle::Billable#add_payment_method` method body. #821
* Remove Rails 6.0 from CI now that it is EOL

### 6.5.0

* Add new configuration option named `send_emails` which can be used to disable the sending of all current and future emails.
  This option can be set to a boolean value or a proc/lambda that returns a boolean value. - @cjilbert504

### 6.4.0

* Introduce `:pay` load hook - @excid3
  Rails no longer allows autoloading during the initialization process. The on_load hook allows you to run code after autoloading, so we can register webhook listeners once autoloading is available.

  To use this, wrap your webhook subscribe calls in the `on_load(:pay)` hook:

  ```ruby
    ActiveSupport.on_load(:pay) do
      Pay::Webhooks.delegator.subscribe "stripe.charge.succeded", ChargeSucceeded
    end
  ```

### 6.3.4

* Import Stimulus.js from dist folder on unpkg

### 6.3.3

* Fix `swap_and_invoice`
* Support passing options through `swap` on Stripe

### 6.3.2

* [SECURITY] Fix XSS vulnerability in back parameter on Stripe payment page
  Previously, an attacker could inject Javascript or redirect the user to any URL by changing the `back` parameter in the URL.
  The `back` parameter is now sanitized and restricted to relative paths.
* Remove unused attributes for `plan` and `quantity` in `app/models/pay/customer.rb`.
* Add explicit requires for `active_support` and `action_mailer` in `lib/pay.rb`. This should provide better errors for anyone not requiring all of Rails.

### 6.3.1

* Fix `retry_past_due_subscriptions` to now call `pay_open_invoices`

### 6.3.0

* Add `payment_failed` email to notify customers of failed payments and update their billing information
  This can be disabled with `Pay.emails.payment_failed = true` if you already use a dunning email service
* `subscription` now sorts by `created_at` to find the latest subscription. This adds compatibility for UUID primary keys on pay tables.
* Add `unpaid` scope to Pay::Subscription
* Add `pay_open_invoices` to Pay::Stripe::Subscription
  If you have a subscription with open invoices (like an unpaid metered billing subscription), you can use this method to pay the open invoices and allow the user to resume the subscription

### 6.2.4

* Set `created_at` on Braintree charges to match transaction created_at
* Sync Braintree payment method during subscription sync since we already have to look it up
* Handle missing Braintree subscription when syncing charge
* Fix `Pay::Charge.payment_processor` scopes to join the customers table

### 6.2.3

* Fix Braintree PaymentMethod sync reference to gateway

### 6.2.2

* Fix `pause_active?` for stripe incorrectly returning `true`
* Refactor Braintree cancel / cancel_now to use sync

### 6.2.1

* Use `paid_through_date` for `ends_at` with canceled subscriptions

### 6.2.0

* Add `Pay::Braintree::Subscription.sync`
* Add `Pay::Braintree::Charge.sync`
* Switch Braintree webhooks to use `sync`
* Automatically save first charge when subscribing with Braintree
* Add `email` for PayPal charges and `username` for Venmo charges on Braintree

### 6.1.2

* Fix `refunds` missing on checkout session completed event.

### 6.1.1

* Cast `Pay.support_email` to `Mail::Address` instead of string. This allows us to easily parse out the address, name, etc for use in Receipts and other places.
* Update Stripe `checkout_session.completed` webhook to sync `latest_charge` for compatibility with Stripe API `2022-11-15` changes

### 6.1.0

* Swapping Braintree subscriptions previously had a bug where if a user had an existing plan and was attempting to switch to a new plan, we would cancel their current plan before subscribing them to the new plan.
  If subscribing to the new plan failed however, the user would then no longer have any plan at all. This has now been resolved by attempting to subscribe to the new plan first, which if fails will raise an error and
  preserve the users current plan.
* Switch `business_name` to `application_name` to receipt & mailers
  The business name is included on receipts & refunds, but emails should show the `application_name` instead in case a business has multiple applications / products
* Use `instance_exec` for `mail_arguments` and `mail_to` so lambda/proc has access to all mailer features
* Add `application_name` to email subjects
* Add links to root_url in emails

### 6.0.3

* Validate PaymentIntent on `swap` and `retry_failed_payment`

### 6.0.2

* Retrieve PaymentIntent via API to ensure it always matches the Pay Stripe API verison

### 6.0.1

* Handle ActiveRecord::RecordNotUnique error during sync and retry
* Add retries to Stripe PaymentMethod.sync
* Fix deprecation warning in tests #735

### 6.0.0

* [Breaking] Require Stripe 8.x
* [Breaking] Update Stripe API to 2022-11-15
* [Breaking] `paddle_paused_from` is now `pause_starts_at:datetime` column
* [Breaking] `active` scope no longer includes paused subscriptions
* [Breaking] Stripe paused subscriptions have changed:
  `pause_behavior=void` subscriptions are now considered `active?` until the end of the current period. This is intended for not providing services for a certain period of time.
  `pause_behavior=mark_uncollectible` is considered active. This is intended for offering services for free.
  `pause_behavior=keep_as_draft` is considered active. This is intended for offering serivces for free but collecting payments later.
* [Breaking] Stripe subscriptions now `always_invoice` when swapping plans. Previously, swap would use `proration_behavior: "create_prorations"`. This caused some confusion when users upgraded plans and weren't charged until the next period. The default will now automatically invoice immediately.
* Adds `pause_behavior:string` column
* Adds `pause_resumes_at:datetime` column
* Adds `metered:boolean` column for easier querying / indexing
* Adds `active_or_paused` scope to retrieve active or paused subscriptions
* Remove `off_session: true` default for Stripe `subscribe`. - @excid3
  Removing this allows Stripe to attach the PaymentMethod to the Customer once confirmed. You can still pass this option in when subscribing if needed. New subscriptions typically are initiated by users, which shouldn't provide this parameter as true.
* Add `Pay::Stripe::PaymentMethod.sync_payment_intent` to sync PaymentMethod from PaymentIntent objects
* Add `Pay::Stripe::PaymentMethod.sync_setup_intent` to sync PaymentMethod from SetupIntent objects
* Add `Pay::Subscription#retry_failed_payment` for retrying `past_due` subscriptions with failed payments
* Fix `swap` from always setting status to `active`. Failed swaps with Stripe will be set to `past_due`.

### 5.0.4

* Prepend Pay webhook listeners so they run before user-defined webhook listeners - @excid3 @cjilbert504
  This is important because a user might define a webhook listener that expects a subscription to be deleted and if the Pay webhook hasn't run yet, the subscription would not be canceled when the user-defined webhook runs.
* Fix Webhook delegator unsubscribe - @excid3 @cjilbert504

* Fix non-deterministic subscription - @feliperaul @excid3

### 5.0.3

* Old Pay::Subscription records may have `nil` or `[]` for subscription_items. In those cases, we will set the quantity on the Stripe Subscription directly - @excid3

### 5.0.2

* Add `metered_subscription_item` to Pay::Subscriptions to easily retrieve the metered subscription item for Stripe subscriptions - @excid3
* Add `not_fake_processor` scope to Pay::Customer - @excid3

### 5.0.1

* Fix typo in Stripe API version - @excid3

### 5.0.0

* Upgrade to Stripe API `2022-08-01` and `stripe` rubygem v7 - @excid3

### 4.2.1

* Ensure Customer is created before creating a setup intent - @excid3 @cjilbert504

### 4.2.0

* ℹ️  Add `"paused"` into `.active` scope and `#active?` on `Pay::Subscription`.
    Stripe marks paused subscriptions with `status: :active` and  `pause_behavior` not null.
    Paddle marks paused subscriptions with `status: :paused`.
    This change allows Pay to treat them both the same. - @cjilbert504 @excid3
* Add `active_without_paused` scope on `Pay::Subsctiption`. This filters out paused subscriptions from the `active` scope. - @cjilbert504 @GALTdea
* Add `status: :paused` to update call in `Pay::Paddle::Subscription#pause`. - @cjilbert504 @excid3
* Change `#paused?` in `Pay::Paddle::Subscription` to check `pay_subscription.status == "paused"` instead of `#paddle_paused_from`. - @cjilbert504 @excid3
    If webhooks have not been utilized, you should run query for any `Pay::Subscriptions` where `status: :active` and `paddle_paused_from` is not null and update to `status: "paused"`.

### 4.1.1

* Expand Stripe discounts and taxes when loading a subscription - @excid3

### 4.1.0

* Store Stripe refunds on the Charge - @excid3
* Include line for each refund in the receipt - @excid3

### 4.0.4

* Fix recording first charge for a subscription - @excid3

### 4.0.3

* Fix tax amounts and skip $0 tax lines in Stripe receipts - @excid3

### 4.0.2

* Support `client_reference_id` on Stripe Checkout Sessions - @excid3 @cjilbert504
  This is helpful when using the Stripe Pricing Table or any Checkout Session. Requires a Signed GlobalID as the value to prevent tampering.

```ruby
::Stripe::Checkout::Session.create(
  mode: "payment",
  client_reference_id: current_user.to_sgid,
  ...
)
```

* Stripe `checkout.session.completed` now syncs payment intents - @excid3

### 4.0.1

* Update `refund!` method in `stripe/charge.rb` to handle multiple refunds on the same charge. - @cjilbert504 @kyleschmolze
* Add configuration options for mailer - @excid3 @le-doude @cjilbert504

```ruby
Pay.setup do |config|
  # Change parent mailer for Pay::UserMailer
  config.parent_mailer = "MyCustomMailer"

  # Change the mailer for Pay
  config.mailer = "MyCustomMailer"
```

### 4.0.0

* [Breaking] Replaced `subscription` and `charge` email params to `pay_subscription` and `pay_charge` respectively. - @cjilbert504
* [Breaking] Replaced `send_emails` with `emails` config. This allows you to customize which emails can be sent independently. - @cjilbert504
```ruby
Pay.setup do |config|
  # Set value to boolean
  config.emails.receipt = true
  # Or set value to a lambda that returns a boolean
  config.emails.subscription_renewing = ->(pay_subscription, price) {
    (price&.type == "recurring") && (price.recurring&.interval == "year")
  }
end
```

* Numericality validation on `Pay::Subscription` has been updated from being `greater_than_or_equal_to: 1` to `greater_than_or_equal_to: 0`. This is because metered billing subscriptions do not have a quantity.

* Stripe Tax support

  Using `pay_customer stripe_attributes: :method_name`, you can add an Address to `Stripe::Customer` objects which will be used for calculating taxes.
  We now record `total_tax_amounts` to `Pay::Charge` records. This includes details for each tax applied to the charge.

  ```ruby
  @user.payment_processor.subscribe(plan: "growth", automatic_tax: { enabled: true })
  ```

* Stripe Metered Billing support
  Removes `quantity` when creating a new subscription (metered billing prices do not allow quantity)
  Adds `create_usage_record` to `Pay::Subscription` for reporting usage on metered billing plans
  Adds `metered_items?` helper to `Pay::Subscription` to easily check if a subscription has any metered billing items
  Adds `Pay::Subscription.with_metered_items` method to query for subscriptions with metered billing items

* Raise error when dependencies are not supported versions. This makes sure you're using supported versions of libraries with Pay.
  Currently supported versions:
    * `stripe ~> 6.0`
    * `braintree ~> 4.7`
    * `paddle_pay ~> 0.2`
    * `receipts ~> 2.0`
* Add `credit_note!` to Stripe charges - @excid3
* `refund!` now issues a Stripe::CreditNote if an invoice is present - @excid3
  > Refunds of charges associated with an Invoice don’t reduce your overall tax liability and don’t show up in Stripe Tax reporting. https://stripe.com/docs/tax/faq#how-do-refunds-work
  > In most cases, you should use credit notes instead of refunds. Credit notes reduce your overall tax liability and show up in Stripe Tax reporting. https://stripe.com/docs/tax/faq#how-do-you-handle-credit-notes
* Stripe.max_network_retries is now set to 2 by default. - @excid3
  This adds idempotency keys automatically to each request so that they can be safely retried.
* Stripe Subscriptons can now be paused and resumed - @excid3
* Separate authorize and capture is now supported on Stripe - @excid3
  ```ruby
  pay_charge = pay_customer.authorize(75_00)
  pay_charge.capture
  pay_charge.capture(amount_to_capture: 50_00) # or with an amount
  ```
* Store `stripe_receipt_url` on Pay::Charge - @mguidetti
* Replace `update_email!` with `update_customer!` - @excid3
* Add options for `cancel_now!` to support `invoice_now` and `prorate` flags for Stripe - @excid3
* Adds `add_payment_processor` to add a payment processor without making it the default - @excid3
* Setting `pay_name` in Stripe Subscription metadata will be used as the `name` on the `Pay::Subscription` - @excid3
* `pay_customer` now supports a `stripe_attributes:` option to add attributes to Stripe::Customers - @excid3
* `pay_customer` now supports a `braintree_attributes:` option to add attributes to Braintree::Customers - @excid3
* `pay_customer` now supports a `default_payment_processor` option to automatically create a Pay::Customer record - @excid3
* Added `enabled_processors` to Pay config. This lets you choose exactly which processors will be enabled. - @cjilbert504
* Add `sync!` method to Pay::Subscription instances - @excid3
* Ignore Stripe charges that don't have a customer ID - @excid3

### 3.0.24

* Make payment method and charges consistent for Fake procsesor - @excid3

### 3.0.23

* Merge Stripe Checkout `session_id` param into `success_url` automatically - @excid3

### 3.0.22

* Update to `@hotwired/stimulus` for payments view - @excid3
* Update test/dummy app to Pay 3 - @excid3

### 3.0.21

* Add `update_customer` methods for SyncCustomer job - @excid3

### 3.0.20

* Safely handle receipts for users without `extra_billing_info` - @excid3

### 3.0.19

* Correctly handle cancelling a paused Paddle subscription - @excid3

### 3.0.18

* Add `generic_trial?` to `Pay::Subscription` for checking if fake processor trial - @excid3
* Charge succeeded should send email even when receipts gem isn't available - @excid3
* Update mailers to use `Pay::Customer#customer_name` - @excid3
* Use `pay_customer` instead of `billable` in mailers - @excid3
* Remove payment methods when cancelling Paddle subscription - @excid3

### 3.0.17

* Convert `paddle_paused_from` to Time - @excid3

### 3.0.16

* Remove hardcoded currency in emails - @excid3

### 3.0.15

* Accept options for `Pay::Currency.format` - @excid3

### 3.0.14

* Add `amount_with_currency` to `Pay::Payment` - @excid3

### 3.0.13

* Add `Pay::Currency` for formatting amounts with currency - @excid3
* Add `amount_with_currency` and `amount_refunded_with_currency` to `Pay::Charge` - @excid3
* Safer pay processor lookup when processor is blank - @excid3
* Store `stripe_account` when syncing Stripe payment methods - @excid3

### 3.0.12

* Add `CHECKOUT_SESSION_ID` to checkout URLs by default and document how to add them - @excid3
* Fix invoice bill_to to use `customer.owner` instead of `owner` - @excid3

### 3.0.11

* Fix Stripe charge.refunded webhook - @excid3

### 3.0.10

* Fix Pay::Subscription charges association - @excid3
* Remove Pay::Charge default sort - @excid3

### 3.0.9

* Fix translation key - @excid3

### 3.0.8

* Better invoice line items format - @excid3

### 3.0.7

* Namespace locales under `pay` - @excid3
* I18n receipt and invoice dates - @excid3
* Add `business_logo` config - @excid3
* Add `refunded?` `partial_refund?` and `full_refund?` methods to `Pay::Charge` - @excid3

### 3.0.6

* Fix payment method sync on customer updated - @excid3

### 3.0.5

* Fix Stripe customer.updated webhook - @excid3

### 3.0.4

* Add retries for payment method sync in case of rate limiting - @excid3
* Add `on_generic_trial?` to Pay::Customer for easier checking - @excid3

### 3.0.3

Yanked

### 3.0.2

* Add payment methods to Pay::Charge `charged_to` helper - @excid3
* Improve `swap` error message - @excid3

### 3.0.1

* Add `rake pay:payment_methods:sync_default` task for easily upgrading to Pay 3 - @excid3

### 3.0.0

See the [UPGRADE](UPGRADE.md) guide for steps on upgrading from Pay 2.x.

* **Requires Rails 6+**
* Migrates `processor` and `processor_id` from models to `Pay::Customer` model
* Replaces include Pay::Billable with pay_customer method
* Replaces include Pay::Merchant with pay_merchant method
* Changes Pay::Charge to associate with Pay::Customer instead of `owner{polymorphic}`
* Changes Pay::Subscription to associate with `Pay::Customer` instead of `owner{polymorphic}`
* Migrates card fields from models to `Pay::PaymentMethod` model
* Queues webhooks in `Pay::Webhook` for processing with ActiveJob to handle large volumes of webhooks
* Subscriptions are automatically canceled when a Pay::Subscription deleted - @stevepolitodesign
* Active subscriptions are canceled when a Pay::Customer's owner is deleted - @stevepolitodesign
* Add `invoice` to Pay::Charge

### 2.7.2

* Don't validate SetupIntent for trialing subscriptions - @archonic
* Validate uniqueness of charges and subscriptions - @excid3
* Better handle out of order webhooks and race conditions - @excid3

### 2.7.1

* Refactor Stripe webhooks to always retrieve latest records - @excid3
* Associate charges with subscriptions if possible - @excid3

### 2.7.0

* Add `Pay::Merchant` and Stripe Connect functionality - @excid3
* Save `currency` on Pay::Charge records - @excid3

### 2.6.11

* Add `subscription` method to payment processor classes for direct access to the processor subscription object.
  The owner is not guaranteed to be on the same payment processor, which can cause problems. - @excid3

### 2.6.10

* Improve the Stripe Checkout URLs so your Rails app doesn't need a `root_url` #309 - @excid3
* Fix `currency` with Stripe Checkout #308 - @excid3

### 2.6.9

* Update Stripe & Braintree default card automatically when the customer is accessed (ie. on charge, subscribe, etc) #300 - @excid3

### 2.6.8

* Add passthrough fallback for paddle payment succeeded webhook #302 - @nm

### 2.6.7

* Add Stripe `payment_intent.succeeded` webhook listener

### 2.6.6

* Improve error wrappers to delegate message to original cause

### 2.6.5

* [NEW] Raise error if payment processor name is nil
* [FIX] Pay::Error now uses the correct message in to_s
* Create braintree customer on update_card if needed

# 2.6.4

* [NEW] Fake payment processor for testing and giving users free access to your application
* [FIX] Delegate trial_ends_at for subscriptions - @archonic

# 2.6.3

* [FIX] Default to empty hash when default_url_options is nil so proper error is raised
* [FIX] Fix inquiry when processor is nil

### 2.6.2

* [FIX] Correctly handle updating payment method in Stripe

### 2.6.1

* [NEW] Add Stripe Customer Billing Portal - @excid3
* Include `customer` on Stripe Checkout sessions - @excid3

### 2.6.0

* [NEW] Stripe Checkout support - @excid3

### 2.5.0

* [BREAKING] Webhooks that can't be verified respond with 400 instead of 200 - @excid3
* [BREAKING] Remove StripeEvent dependency - excid3
* [BREAKING] Remove old configuration for mailer subjects in favor of locales - @excid3
* [NEW] Add `Pay::Webhook.delegator` for subscribing to webhooks - @excid3

### 2.4.4

* [Fix] Fixed missing require for version file - @excid3

### 2.4.3

* Add Stripe app info and join the Stripe Partner program for better support for Pay! - @excid3

### 2.4.2

* [FIX] Update migration to check for symobl keys on ActiveRecord adapter with Rails 6.1 - @excid3

### 2.4.1

* [FIX] Move Paddle logic into paddle methods - @excid3

### 2.4.0

* [BREAKING] Use locales for email subjects and remove configuration - @excid3

### 2.3.1

* [FIX] Subject for payment action required emails referenced an invalid config - @excid3

### 2.3.0

* Add `data` json column to Charge and Subscription models - @excid3

To add the new migrations to your app, run:

```
rails pay:install:migrations
```

* Add Paddle initial support - @nm
* `Pay.model_parent_class` defaults to `ApplicationRecord` - @excid3
* Test suite now runs against sqlite, mysql, and postgresql - @excid3
* [FIX] Lookup billable on invoice.payment_action_required events - @excid3

### 2.2.2

* Bugfixes

### 2.2.1

* [NEW] Allow passing `?back=/path/to/item` for customizing the back link for SCA payments page

### 2.2.0

Stripe API 2020-08-27 changes:

* Use `proration_behavior` instead of `prorate` for Stripe subscription changes
* Switch to `::Stripe::Subscription.create` instead of `customer.subscriptions` as Stripe no longer includes this by default for performance
* Set Stripe API version for easier gem management

### 2.1.3

* Add support for `quantity` option on `subscribe` for subscription quantities
* Added `Pay::BraintreeAuthorizationError` to catch Braintree actions
  with malformed data or unauthorized API access.

### 2.1.2

* [FIX] Remove old billable migration

### 2.1.1

* [FIX] The `charge` method now raises `Pay::BraintreeError` when a
  charge fails. This makes it work consistently with the Stripe
  implementation which raises an error on charge failure.

### 2.1.0

* [BREAKING] Subscription & Charge associations to `owner` are now polymorphic.

  Requires adding `owner_type:string` to both Pay::Charge and Pay::Subscription models and setting the value for all existing records to your model name.

```ruby
class AddOwnerTypeToPay < ActiveRecord::Migration[6.0]
  def change
    add_column :pay_charges, :owner_type, :string
    add_column :pay_subscriptions, :owner_type, :string

    # Backfill owner_type column to match your Billable model
    Pay::Charge.update_all owner_type: "User"
    Pay::Subscription.update_all owner_type: "User"
  end
end
```

  `Pay.billable_class` is now deprecated and will be removed in a future version. You should also update your existing Pay migrations to reference the `:users` table rather than `Pay.billable_class` and any other code you may have that references this method.

### 2.0.3

* [FIX] Stripe subscription cancel shouldn't change status
* [FIX] Stripe test payment methods should now work (ie. `pm_card_visa`)

### 2.0.2

* [FIX] Styling tweaks for payment intent page

### 2.0.1

* [FIX] Stripe Refund and Charge references weren't matching the right
  class

### 2.0.0

* [NEW] Stripe SCA support
* [BREAKING] Requires using PaymentMethods instead of Source and Tokens
* [BREAKING] Drops Ruby 2.4 support
* [BREAKING] `automount_webhook_routes` config option has been renamed to `automount_routes`
* [BREAKING]`webhooks_path` config option has been renamed to `routes_path`
* Added `status` column to payments to keep in sync with Stripe. We're
  also adding statuses to Braintree subscriptions to keep them in sync as best we can.
* Added `payments#show` route to handle SCA payments that require action
* Added webhook handler for payments that require action
* Added `trial_period_days` when creating a subscription that works the
  same on Stripe and Braintree

### 1.0.3

* Set default from email to `Pay.support_email`

### 1.0.2

* Add `on_trial_or_subscribed?` convenience method

### 1.0.1

* Removed Rails HTML Sanitizer dependency since it wasn't being used

### 1.0.0

* Add `stripe?`, `braintree?`, and `paypal?` to Pay::Charge
* Add webhook mounting and path options

### 1.0.0.beta4 - 2019-03-26

* Makes `stripe?`, `braintree?`, and `paypal?` helper methods always
  available on Billable.

### 1.0.0.beta3 - 2019-03-12

* Update migration to reference Billable instead of Users

### 1.0.0.beta2 - 2019-03-11

* Check ENV first when looking up keys to allow for overrides
