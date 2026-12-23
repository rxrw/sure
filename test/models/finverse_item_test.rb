require "test_helper"

class FinverseItemTest < ActiveSupport::TestCase
  test "the provider sync discovers deposits and only fetches transactions after linking" do
    account = accounts(:depository)
    account.entries.where(entryable_type: "Transaction").delete_all
    item = account.family.finverse_items.create!(login_identity_id: "identity", name: "Finverse",
      access_token: "identity-token", refresh_token: "refresh", token_expires_at: 1.hour.from_now)
    deposit = {
      "account_id" => "deposit", "account_type" => { "type" => "DEPOSIT" },
      "account_name" => "Current", "account_currency" => account.currency,
      "ledger_balance" => { "currency" => account.currency, "value" => "300.12" }
    }
    provider = mock
    item.stubs(:provider).returns(provider)
    FinverseItem.stubs(:available?).returns(true)
    provider.expects(:identity).with("identity-token").twice.returns(
      "login_identity_id" => "identity", "institution_id" => "bank", "status" => "DATA_RETRIEVAL_COMPLETE",
      "last_success" => Time.current.iso8601, "product_status" => { "online_transactions" => { "status" => "SUCCESS" } }
    )
    provider.expects(:accounts).with("identity-token").twice.returns(
      "institution" => { "institution_name" => "Test Bank" },
      "accounts" => [ deposit, deposit.merge("account_id" => "card", "account_type" => { "type" => "CARD" }) ]
    )

    assert_nothing_raised { item.perform_sync(item.syncs.create!) }
    assert_equal [ "deposit" ], item.finverse_accounts.pluck(:account_id)
    assert_equal "Test Bank", item.reload.name
    assert item.pending_account_setup?
    assert_empty item.accounts

    bank_account = item.finverse_accounts.sole
    bank_account.link!(account, start_date: Date.current.yesterday)
    provider.expects(:transactions).with("identity-token", account_id: "deposit", since: Date.current.yesterday).once.returns([
      { "account_id" => "deposit", "transaction_id" => "charge", "posted_date" => Date.current.iso8601,
        "description" => "Shop", "is_pending" => false, "amount" => { "value" => "-12.00", "currency" => account.currency } }
    ])

    sync = item.syncs.create!
    item.perform_sync(sync)
    assert_equal BigDecimal("12"), account.entries.where(source: "finverse").sole.amount
    assert_equal BigDecimal("300.12"), account.reload.balance
    assert_equal account, sync.children.sole.syncable
    assert_not item.reload.pending_account_setup?
  end
end
