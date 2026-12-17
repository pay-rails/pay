# frozen_string_literal: true

module Pay
  class Subscription < Pay::ApplicationRecord
    # Associations
    belongs_to :customer, touch: true
    belongs_to :payment_method, optional: true, primary_key: :processor_id
    has_many :charges

    # Scopes
    scope :for_name, ->(name) { where(name: name) }
    scope :on_trial, -> { where(status: ["trialing", "active"]).where("trial_ends_at > ?", Time.current) }
    scope :canceled, -> { where.not(ends_at: nil) }
    scope :cancelled, -> { canceled }
    scope :on_grace_period, -> { where("#{table_name}.ends_at IS NOT NULL AND #{table_name}.ends_at > ?", Time.current) }
    scope :not_ended, -> { where("#{table_name}.ends_at IS NULL OR #{table_name}.ends_at > ?", Time.current) }
    scope :active, -> { where(status: "active").pause_not_started.not_ended.or(on_trial) }
    scope :paused, -> { where(status: "paused").or(where("pause_starts_at <= ?", Time.current)) }
    scope :pause_not_started, -> { where("pause_starts_at IS NULL OR pause_starts_at > ?", Time.current) }
    scope :active_or_paused, -> { active.or(paused) }
    scope :incomplete, -> { where(status: :incomplete) }
    scope :past_due, -> { where(status: :past_due) }
    scope :unpaid, -> { where(status: :unpaid) }
    scope :metered, -> { where(metered: true) }
    scope :with_active_customer, -> { joins(:customer).merge(Customer.active) }
    scope :with_deleted_customer, -> { joins(:customer).merge(Customer.deleted) }

    # Callbacks
    before_destroy :cancel_before_destroy

    # Validations
    validates :name, presence: true
    validates :processor_id, presence: true
    validates :processor_plan, presence: true
    validates :quantity, presence: true, numericality: {only_integer: true, greater_than_or_equal_to: 0}
    validates :status, presence: true

    # Helper methods for payment processors
    %w[braintree stripe paddle_billing paddle_classic lemon_squeezy fake_processor].each do |processor_name|
      # Everything is inlined into the generated source so the scope lambda captures no variables,
      # which lets Rails make it Ractor-shareable, and the predicate is a plain method rather than a
      # closure, which lets a non-main Ractor call it.
      class_eval <<~RUBY, __FILE__, __LINE__ + 1
        scope :#{processor_name}, -> { joins(:customer).where(pay_customers: {processor: "#{processor_name}"}) }

        def #{processor_name}?
          customer.processor == "#{processor_name}"
        end
      RUBY
    end

    delegate :owner, to: :customer

    def self.find_by_processor_and_id(processor, processor_id)
      joins(:customer).find_by(processor_id: processor_id, pay_customers: {processor: processor})
    end

    def sync!(**options)
      self.class.sync(processor_id, **options)
      reload
    end

    def generic_trial?
      fake_processor? && trial_ends_at?
    end

    # Does not include the last second of the trial
    def on_trial?
      return false if ended?
      trial_ends_at? && trial_ends_at > Time.current
    end

    def trial_ended?
      return true if ended?
      trial_ends_at? && trial_ends_at <= Time.current
    end

    def canceled?
      ends_at?
    end

    def cancelled?
      canceled?
    end

    def ended?
      ends_at? && ends_at <= Time.current
    end

    def on_grace_period?
      ends_at? && ends_at > Time.current
    end

    # If you cancel during a trial, you should still retain access until the end of the trial
    # Otherwise a subscription is active unless it has ended or is currently paused
    # Check the subscription status so we don't accidentally consider "incomplete", "unpaid", or other statuses as active
    def active?
      ["trialing", "active"].include?(status) &&
        (!(canceled? || paused?) || on_trial? || on_grace_period?)
    end

    def cancel_on_destroy?
      active?
    end

    def cancel_after_owner_destroy!
      cancel_now! if cancel_on_destroy?
    end

    def past_due?
      status == "past_due"
    end

    def unpaid?
      status == "unpaid"
    end

    def incomplete?
      status == "incomplete"
    end

    def has_incomplete_payment?
      past_due? || incomplete?
    end

    def swap_and_invoice(plan)
      Pay.deprecator.warn "Pay::Subscription#swap_and_invoice is deprecated, use swap instead"
      swap(plan)
    end

    private

    def cancel_before_destroy
      cancel_now! if cancel_on_destroy?
    rescue => e
      Rails.logger.info "[Pay] Unable to automatically cancel subscription `#{customer.processor} #{id}`: #{e.message}"
    end
  end
end

ActiveSupport.run_load_hooks :pay_subscription, Pay::Subscription
