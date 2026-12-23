require "test_helper"

class FinverseItemTest < ActiveSupport::TestCase
  test "the provider sync discovers deposits and only fetches transactions after linking" do
    account = accounts(:depository)
    account.entries.where(entryable_type: "Transaction").delete_all
    item = account.family.finverse_items.create!(login_identity_id: "identity", name: "Finverse", status: :requires_update,
      access_token: "identity-token", refresh_token: "refresh", token_expires_at: 1.hour.from_now)
    deposit = {
      "account_id" => "deposit", "account_type" => { "type" => "DEPOSIT" },
      "account_name" => "Current", "account_currency" => account.currency,
      "ledger_balance" => { "currency" => account.currency, "value" => "300.12" }
    }
    provider = mock
    item.stubs(:provider).returns(provider)
    FinverseItem.stubs(:available?).returns(true)
    granted_at = 1.hour.ago.iso8601
    provider.expects(:identity).with("identity-token").twice.returns(
      "login_identity_id" => "identity", "institution_id" => "bank", "status" => "DATA_RETRIEVAL_COMPLETE",
      "permissions_grant_date" => granted_at, "permissions_expiry_date" => granted_at,
      "last_success" => Time.current.iso8601, "product_status" => { "online_transactions" => { "status" => "SUCCESS" } }
    )
    provider.expects(:accounts).with("identity-token").twice.returns(
      "institution" => { "institution_name" => "Test Bank" },
      "accounts" => [
        deposit,
        deposit.merge("account_id" => "card", "account_type" => { "type" => "CARD" }),
        deposit.merge("account_id" => "no-fixed-currency", "account_currency" => "XXX")
      ]
    )

    assert_nothing_raised { item.perform_sync(item.syncs.create!) }
    assert_equal [ "deposit" ], item.finverse_accounts.pluck(:account_id)
    assert_equal "Test Bank", item.reload.name
    assert item.good?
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

  test "a distinct past consent expiry still blocks account requests" do
    item = families(:empty).finverse_items.create!(login_identity_id: "expired", name: "Finverse",
      access_token: "identity-token", refresh_token: "refresh", token_expires_at: 1.hour.from_now)
    FinverseItem.stubs(:available?).returns(true)
    provider = mock
    item.stubs(:provider).returns(provider)
    provider.expects(:identity).with("identity-token").returns(
      "login_identity_id" => "expired", "status" => "DATA_AVAILABLE",
      "permissions_grant_date" => 2.hours.ago.iso8601, "permissions_expiry_date" => 1.hour.ago.iso8601,
      "last_success" => 30.minutes.ago.iso8601
    )
    provider.expects(:accounts).never

    assert_raises(Provider::Finverse::ReauthorizationRequired) { item.import_latest_finverse_data }
    assert item.reload.requires_update?
  end

  test "credit cards sync their ledger balances as debt and only link to credit cards" do
    account = accounts(:credit_card)
    account.entries.where(entryable_type: "Transaction").delete_all
    item = account.family.finverse_items.create!(login_identity_id: "card-identity", name: "Finverse",
      access_token: "identity-token", refresh_token: "refresh", token_expires_at: 1.hour.from_now)
    snapshot = { "account_id" => "card", "account_type" => { "type" => "CARD", "subtype" => "CREDIT_CARD" },
      "account_name" => "Card", "account_currency" => account.currency,
      "ledger_balance" => { "currency" => account.currency, "value" => "-230.12" } }
    card = item.finverse_accounts.build(account_id: "card")
    card.update_snapshot!(snapshot)
    assert_equal "CreditCard", card.accountable_type
    assert_raises(FinverseAccount::AccountDataError) do
      card.link!(accounts(:depository), start_date: Date.current.yesterday)
    end
    card.link!(account, start_date: Date.current.yesterday)
    provider = mock
    provider.expects(:transactions).returns([])
    card.import!(provider: provider, token: "identity-token", snapshot: snapshot,
      snapshot_at: Time.current, requested_start: nil)
    assert_equal BigDecimal("230.12"), card.reload.current_balance
  end

  test "a disabled deposit can be mapped without activating the ledger account" do
    account = accounts(:depository)
    account.update!(status: :disabled)
    latest = account.entries.where(entryable_type: "Transaction").maximum(:date)
    start = latest ? latest.tomorrow : Date.current
    item = account.family.finverse_items.create!(login_identity_id: "disabled-identity", name: "Finverse",
      access_token: "identity-token", refresh_token: "refresh", token_expires_at: 1.hour.from_now)
    deposit = item.finverse_accounts.create!(account_id: "deposit", name: "Deposit", currency: account.currency)
    deposit.link!(account, start_date: start)
    assert_equal account, deposit.reload.account
    assert account.reload.disabled?
  end
end
