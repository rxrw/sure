require "test_helper"

class FinverseAccountTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @item = @account.family.finverse_items.create!(login_identity_id: "identity", name: "HK test bank",
      access_token: "test-token", refresh_token: "test-refresh", token_expires_at: 1.hour.from_now)
    @bank_account = @item.finverse_accounts.create!(account_id: "a", name: "Checking", currency: @account.currency)
    @start = Date.current - 3
    @snapshot = { "ledger_balance" => { "currency" => @account.currency, "value" => "100.12" } }
    @provider = mock
  end

  test "new entries are deduplicated and pre-cutover history and pending entries stay out" do
    @account.entries.where(entryable_type: "Transaction").delete_all
    @bank_account.link!(@account, start_date: @start)
    @provider.expects(:transactions).with("test-token", account_id: "a", since: @start).twice.returns([
      transaction("older", @start.prev_day, "999.99"),
      transaction("debit", @start, "-12.34"),
      transaction("credit", @start + 1, "50.12"),
      transaction("hold", @start, "-9.23").merge("is_pending" => true)
    ])

    run_import
    run_import(requested_start: @start)
    entries = @account.entries.where(source: "finverse")
    assert_equal({ "credit" => BigDecimal("-50.12"), "debit" => BigDecimal("12.34") }, entries.pluck(:external_id, :amount).to_h)
    assert_equal BigDecimal("100.12"), @account.reload.balance
  end

  test "the same bank snapshot needs no transaction fetch and a newer one checks a recent window" do
    @account.entries.where(entryable_type: "Transaction").delete_all
    opening = Date.current - 30
    first_snapshot = Time.current.beginning_of_hour
    previous_window_start = first_snapshot.in_time_zone("Asia/Hong_Kong").to_date - FinverseAccount::LOOKBACK_DAYS
    @bank_account.link!(@account, start_date: opening)

    @provider.expects(:transactions).with("test-token", account_id: "a", since: opening).once.returns([])
    @provider.expects(:transactions).with("test-token", account_id: "a", since: previous_window_start).once.returns([])

    run_import(snapshot_at: first_snapshot)
    run_import(snapshot_at: first_snapshot)
    run_import(snapshot_at: first_snapshot + 1.minute)
    assert_equal first_snapshot + 1.minute, @bank_account.reload.last_imported_snapshot_at
  end

  test "a later bank posting links to the payment notice and can be replayed" do
    @account.entries.where(entryable_type: "Transaction").delete_all
    @bank_account.link!(@account, start_date: @start)
    category = categories(:food_and_drink)
    payment = payment_notice("a", @start, category: category)
    posted = transaction("debit", @start + 1, "-12.34").merge("merchant_name" => "Example Shop")
    @provider.expects(:transactions).twice.returns([ posted, transaction("other", @start, "-9.99") ])

    run_import
    run_import(requested_start: @start)

    assert_equal [ "other" ], @account.entries.where(source: "finverse").pluck(:external_id)
    payment.reload
    assert_equal @start, payment.date
    assert_equal "Example Shop, Kowloon", payment.name
    assert_equal category, payment.transaction.category
    assert_equal({ "transaction_id" => "debit", "posted_date" => (@start + 1).iso8601,
      "name" => "Example Shop - Bank memo" }, payment.transaction.extra.fetch("finverse"))
  end

  test "a single bank posting cannot choose between two identical payment notices" do
    @account.entries.where(entryable_type: "Transaction").delete_all
    @bank_account.link!(@account, start_date: @start)
    first = payment_notice("a", @start)
    second = payment_notice("b", @start + 1)
    @provider.expects(:transactions).returns([
      transaction("debit", @start + 2, "-12.34").merge("merchant_name" => "Example Shop")
    ])

    assert_raises(FinverseAccount::AccountDataError) { run_import }
    assert_empty @account.entries.where(source: "finverse")
    assert_nil first.reload.transaction.extra&.dig("finverse")
    assert_nil second.reload.transaction.extra&.dig("finverse")
  end

  test "an overlapping manual transaction rolls back the Finverse entries and balance together" do
    @account.entries.where(entryable_type: "Transaction").delete_all
    @bank_account.link!(@account, start_date: @start)
    @account.entries.create!(entryable: Transaction.new, name: "Manual item", amount: 12.34, currency: @account.currency, date: @start)
    old_balance = @account.reload.balance
    @provider.expects(:transactions).returns([
      transaction("unique", @start, "-1.23"),
      transaction("overlaps", @start, "-12.34")
    ])

    assert_raises(FinverseAccount::AccountDataError) { run_import }
    assert_empty @account.entries.where(source: "finverse")
    assert_equal old_balance, @account.reload.balance
  end

  test "attaching an existing account rejects overlapping history and already linked accounts" do
    @account.entries.create!(entryable: Transaction.new, name: "Prior item", amount: 12, currency: @account.currency, date: @start)

    assert_raises(FinverseAccount::AccountDataError) { @bank_account.link!(@account, start_date: @start) }
    assert_raises(FinverseAccount::AccountDataError) { @bank_account.link!(accounts(:connected), start_date: Date.current) }
    assert_nil @bank_account.reload.account
  end

  private
    def payment_notice(reference, date, category: nil)
      @account.entries.create!(entryable: Transaction.new(category: category), name: "Example Shop, Kowloon",
        amount: 12.34, currency: @account.currency, date: date, source: "openclaw-finance",
        external_id: "notice:payment:#{reference * 64}", notes: "支付通知汇总｜#{date} 12:00:00｜商户消费｜支付成功")
    end

    def run_import(requested_start: nil, snapshot_at: Time.current.beginning_of_hour)
      @bank_account.import!(provider: @provider, token: "test-token", snapshot: @snapshot,
                            snapshot_at: snapshot_at, requested_start: requested_start)
    end

    def transaction(id, date, value)
      {
        "transaction_id" => id, "account_id" => "a", "posted_date" => date.iso8601,
        "description" => "Bank memo", "amount" => { "currency" => @account.currency, "value" => value }
      }
    end
end
