# Using Pay with Stripe

Stripe has multiple options for payments

* [Stripe Checkout](https://stripe.com/payments/checkout) - Hosted pages for payments (you'll redirect users to Stripe)
* [Stripe Elements](https://stripe.com/payments/elements) - Payment fields on your site

## Prices & Plans

Stripe introduced Products & Prices to support more payment options. Previously, they had a concept called Plan that was for subscriptions. Pay supports both `Price IDs` and `Plan IDs` when subscribing.

```ruby
@user.payment_processor.subscribe(plan: "price_1234")
@user.payment_processor.subscribe(plan: "plan_1234")
```

Multiple subscription items in a single subscription can be passed in as `items`:

```ruby
@user.payment_processor.subscribe(
  items: [
    {price: "price_1234"},
    {price: "price_5678"}
  ]
)
```

See: https://stripe.com/docs/api/subscriptions/create

## Promotion Codes

Promotion codes are customer-facing coupon codes that can be applied in several ways.

You can apply a promotion code on the Stripe::Customer to have it automatically apply to all Subscriptions.

```ruby
@user.payment_processor.update_api_record(promotion_code: "promo_1234")
```

Promotion codes can also be applied directly to a subscription:
```ruby
@user.payment_processor.subscribe(plan: "plan_1234", promotion_code: "promo_1234")
```

Stripe Checkout can also accept promotion codes by enabling the flag:
```ruby
@checkout_session = current_user.payment_processor.checkout(
  mode: "payment",
  line_items: "price_1ILVZaKXBGcbgpbZQ26kgXWG",
  allow_promotion_codes: true
)
```

## Failed Payments

Subscriptions that fail payments will be set to `past_due` status.

If all attempts are exhausted, Stripe will either leave the subscription as `past_due`, `canceled`, or set it as `unpaid` depending on the settings in your Stripe account.

We recommend marking subscriptions as `unpaid`. Pay treats this subscription as inactive. You can display it and allow the user to pay their outstanding invoice in order to resume their subscription.

For metered billing, this is helpful since invoices aren't issued until the customer has used your product. If you allow them to resubscribe without paying the outstanding invoice, they could use your product for free. You should force them to pay the outstanding invoice instead of allowing them to start a new subscription.

For standard billing, the user pre-pays for a month. They can resume the `unpaid` subscription or start a new subscription without over/under charging them.

When a customer sets a new default payment method, Pay retries the open invoices of their `past_due` subscriptions right away. Stripe charges a subscription's own payment method before the customer's default, though, and Stripe Checkout sets one on every subscription it creates with a payment method. Those subscriptions keep charging the old card.

If your customers have one payment method for all their subscriptions, like a billing page with a single "Update payment method" button, turn on:

```ruby
# config/initializers/pay.rb
Pay::Stripe.apply_payment_method_to_subscriptions = true
```

Pay then keeps that payment method on the Stripe customer, as their default:

* When Stripe Checkout creates a subscription with a payment method, Pay makes it the customer's default and removes it from the subscription.
* When a customer pays an invoice with a card saved to their Stripe customer, Pay makes that card their default if it's newer than the current one, for example a new card on Stripe's hosted invoice page. Any payment method the subscription still has of its own, as one saved before you turned this on, is cleared, so its next invoices charge the default.
* When the customer's default changes, Pay clears any payment method set on their subscriptions, then retries past due invoices. Subscriptions paid by sending invoices are left alone.

A customer with several subscriptions shares one payment method across all of them, so paying one past due invoice with a new card also retries the others. With Stripe Connect, the option applies to connected accounts' customers too.

## Deleting an account

When you destroy a model that uses `pay_customer`, Pay cancels its Stripe subscriptions after the transaction commits. This includes subscriptions with paused collection and those marked `past_due`, `unpaid`, `paused`, or `incomplete`. Pay keeps the customer and subscription records for billing history.

Use `destroy` or `destroy!` so Rails runs the callback. Methods such as `delete` and `delete_all` skip it. If a Stripe request fails, Pay retries that subscription through [Active Job](../2_configuration.md#background-jobs). Apps with multiple Stripe accounts should make sure `client_options` can select the correct API key from the Pay customer after its owner is gone.

## Stripe Terminal

Collecting in-person payments with Stripe Terminal is also easy with Pay. You can use the `terminal_charge` method to create a charge with the `card_present` payment method type and manual capture to be used with Terminal.

```ruby
payment_intent = current_user.payment_processor.terminal_charge(10_00)
```

## Next

See [Credentials](2_credentials.md)
