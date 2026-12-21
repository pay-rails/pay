require "test_helper"

class Pay::CurrencyTest < ActiveSupport::TestCase
  {"integers" => 15_39, "strings" => "1539"}.each do |type, amount|
    test "formats amounts from #{type} in different currencies" do
      assert_equal "$15.39", Pay::Currency.format(amount, currency: :usd)
      assert_equal "1 539 Ft", Pay::Currency.format(amount, currency: :huf)
      assert_equal "€15,39", Pay::Currency.format(amount, currency: :eur)
      assert_equal "¥1,539", Pay::Currency.format(amount, currency: :jpy)
      assert_equal "¥15.39", Pay::Currency.format(amount, currency: :cny)
      assert_equal "£15.39", Pay::Currency.format(amount, currency: :gbp)
      assert_equal "1.539 ع.د", Pay::Currency.format(amount, currency: :iqd)
    end
  end

  test "defaults to :usd if currency nil" do
    assert_equal "$15.39", Pay::Currency.format(15_39, currency: nil)
  end

  test "options" do
    assert_equal "$15", Pay::Currency.format(15_39, currency: nil, precision: 0)
  end

  test "additional precision" do
    assert_equal "$0.008", Pay::Currency.format(0.8, currency: nil)
  end

  test "additional precision from string" do
    assert_equal "$0.008", Pay::Currency.format("0.8", currency: nil)
  end

  test "ignores trailing zeros in BigDecimal and decimal string amounts" do
    assert_equal "$19.99", Pay::Currency.format(BigDecimal("1999"), currency: :usd)
    assert_equal "¥1,000", Pay::Currency.format(BigDecimal("1000"), currency: :jpy)
    assert_equal "$0.008", Pay::Currency.format(BigDecimal("0.8"), currency: :usd)
    assert_equal "$19.99", Pay::Currency.format("1999.0", currency: :usd)
    assert_equal "$0.008", Pay::Currency.format("0.80", currency: :usd)
  end

  test "converts main unit amounts to subunits" do
    assert_equal 19_99, Pay::Currency.to_subunit("19.99", currency: "USD")
    assert_equal 1000, Pay::Currency.to_subunit("1000", currency: "JPY")
    assert_equal 1234, Pay::Currency.to_subunit("1.234", currency: "KWD")
  end

  test "converts subunit amounts to main unit strings" do
    assert_equal "19.99", Pay::Currency.from_subunit(19_99, currency: "usd")
    assert_equal "1000", Pay::Currency.from_subunit(1000, currency: "jpy")
    assert_equal "1.234", Pay::Currency.from_subunit(1234, currency: "kwd")
  end

  test "converts subunit amounts to main unit strings regardless of locale" do
    available_locales = I18n.available_locales
    I18n.available_locales += [:pay_test_comma]
    I18n.backend.store_translations(:pay_test_comma, number: {format: {separator: ",", delimiter: "."}})
    I18n.with_locale(:pay_test_comma) do
      assert_equal "1999.99", Pay::Currency.from_subunit(1999_99, currency: "usd")
    end
  ensure
    I18n.available_locales = available_locales
  end

  test "converts missing and unknown currencies like dollars" do
    assert_equal 19_99, Pay::Currency.to_subunit("19.99", currency: nil)
    assert_equal "19.99", Pay::Currency.from_subunit(19_99, currency: "zzz")
  end
end
