require "test_helper"

class Provider::FinverseTest < ActiveSupport::TestCase
  setup do
    @provider = Provider::Finverse.new(client_id: "test-id", client_secret: "test-secret",
                                       redirect_uri: "https://sure.test/finverse_items/callback")
  end

  test "creates a Hong Kong bank data link and exchanges the callback code as form data" do
    stub_request(:post, "https://api.prod.finverse.net/auth/customer/token")
      .with(body: { grant_type: "client_credentials", client_id: "test-id", client_secret: "test-secret" })
      .to_return(json(access_token: "customer-token"))
    stub_request(:post, "https://api.prod.finverse.net/link/token")
      .with(headers: { "Authorization" => "Bearer customer-token" }, body: hash_including(
        state: "test-state", user_id: "family", countries: [ "HKG" ], response_mode: "form_post",
        products_requested: %w[ACCOUNTS TRANSACTIONS], redirect_uri: "https://sure.test/finverse_items/callback"
      ))
      .to_return(json(link_url: "https://link.prod.finverse.net/onboarding"))
    stub_request(:post, "https://api.prod.finverse.net/auth/token")
      .with(headers: { "Authorization" => "Bearer customer-token", "Content-Type" => "application/x-www-form-urlencoded" },
            body: { grant_type: "authorization_code", code: "test-code", client_id: "test-id",
                    redirect_uri: "https://sure.test/finverse_items/callback" })
      .to_return(json(access_token: "identity-token"))

    assert_equal "https://link.prod.finverse.net/onboarding", @provider.link_url(user_id: "family", state: "test-state")
    assert_equal "identity-token", @provider.exchange_code("test-code").fetch("access_token")
  end

  test "paginates using the actual received count and keeps decimal precision" do
    transactions_request(0).to_return(body: '{"total_transactions":2,"transactions":[{"transaction_id":"t1","account_id":"a","amount":{"value":12.34000001}}]}')
    transactions_request(1).to_return(json(total_transactions: 2, transactions: [ { transaction_id: "t2", account_id: "a" } ]))

    transactions = @provider.transactions("identity-token", account_id: "a")
    assert_equal %w[t1 t2], transactions.pluck("transaction_id")
    assert_equal BigDecimal("12.34000001"), transactions.first.dig("amount", "value")
  end

  test "an incremental fetch stops at a date-ordered page before the requested window" do
    yesterday = Date.current.yesterday
    transactions_request(0).to_return(json(total_transactions: 2, transactions: [
      { transaction_id: "older", account_id: "a", posted_date: yesterday.iso8601 }
    ]))
    additional_page = transactions_request(1).to_return(json(total_transactions: 2, transactions: []))

    transactions = @provider.transactions("identity-token", account_id: "a", since: Date.current)
    assert_equal [ "older" ], transactions.pluck("transaction_id")
    assert_not_requested additional_page
  end

  test "rejects repeat pages rather than returning an incomplete result" do
    transactions_request(0).to_return(json(total_transactions: 2, transactions: [ { transaction_id: "t1", account_id: "a" } ]))
    transactions_request(1).to_return(json(total_transactions: 2, transactions: [ { transaction_id: "t1", account_id: "a" } ]))

    assert_raises(Provider::Finverse::ApiError) { @provider.transactions("identity-token", account_id: "a") }
  end

  private
    def transactions_request(offset)
      stub_request(:get, "https://api.prod.finverse.net/transactions/a")
        .with(query: { offset: offset, limit: 500 }, headers: { "Authorization" => "Bearer identity-token" })
    end

    def json(body)
      { body: body.to_json, headers: { "Content-Type" => "application/json" } }
    end
end
