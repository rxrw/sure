# frozen_string_literal: true

class Provider::Finverse
  include HTTParty
  include Provider::HttpTransport

  base_uri "https://api.prod.finverse.net"
  headers "Accept" => "application/json"
  default_options.merge!(timeout: 25, follow_redirects: false)

  class ApiError < StandardError; end
  class ReauthorizationRequired < ApiError; end

  PAGE_SIZE = 500
  MAX_PAGES = 100

  def self.configured?
    %w[FINVERSE_CLIENT_ID FINVERSE_CLIENT_SECRET FINVERSE_REDIRECT_URI].all? { |key| ENV[key].present? }
  end

  def initialize(client_id: ENV["FINVERSE_CLIENT_ID"], client_secret: ENV["FINVERSE_CLIENT_SECRET"], redirect_uri: ENV["FINVERSE_REDIRECT_URI"])
    @client_id = client_id
    @client_secret = client_secret
    @redirect_uri = redirect_uri
  end

  def link_url(user_id:, state:, login_identity_id: nil)
    request(:post, "/link/token", token: customer_token, body: {
      client_id: @client_id,
      user_id: user_id,
      login_identity_id: login_identity_id,
      redirect_uri: @redirect_uri,
      state: state,
      grant_type: "client_credentials",
      response_type: "code",
      response_mode: "form_post",
      ui_mode: "redirect",
      link_mode: "real",
      countries: [ "HKG" ],
      products_requested: %w[ACCOUNTS TRANSACTIONS],
      automatic_data_refresh: "ON"
    }.compact).fetch("link_url")
  end

  def exchange_code(code)
    request(:post, "/auth/token", token: customer_token, form: true, body: {
      code: code,
      grant_type: "authorization_code",
      client_id: @client_id,
      redirect_uri: @redirect_uri
    })
  end

  def renew_token(refresh_token)
    request(:post, "/auth/token/refresh", token: customer_token, body: { refresh_token: refresh_token })
  end

  def identity(token)
    request(:get, "/login_identity", token: token).fetch("login_identity")
  end

  def accounts(token)
    request(:get, "/accounts", token: token)
  end

  # Finverse returns newest first. A page of dated transactions older than
  # the requested window proves there is no more history to import.
  def transactions(token, account_id:, since: nil)
    path = "/transactions/#{ERB::Util.url_encode(account_id)}"
    records = []
    identifiers = Set.new
    expected_total = nil

    MAX_PAGES.times do
      result = request(:get, path, token: token, query: { offset: records.length, limit: PAGE_SIZE })
      total = result["total_transactions"]
      page = result.fetch("transactions", [])
      unless total.is_a?(Integer) && total >= 0 && page.is_a?(Array)
        raise ApiError, "Finverse returned invalid transaction pagination"
      end

      expected_total ||= total
      break if total != expected_total

      page.each do |record|
        id = record.is_a?(Hash) && record["transaction_id"]
        unless id.is_a?(String) && id.present? && identifiers.add?(id) && record["account_id"] == account_id
          raise ApiError, "Finverse returned a duplicate or invalid transaction"
        end
      end

      records.concat(page)
      return records if records.length == total
      break if page.empty? || records.length > total
      return records if since && older_page?(page, since)
    end

    raise ApiError, "Finverse did not return a complete transaction list"
  end

  def unlink(token)
    request(:delete, "/login_identity", token: token)
  end

  private
    def older_page?(page, since)
      page.all? { |record| record["posted_date"].present? && Date.iso8601(record["posted_date"]) < since }
    rescue Date::Error, TypeError
      false
    end

    def customer_token
      @customer_token ||= request(:post, "/auth/customer/token", body: {
        client_id: @client_id, client_secret: @client_secret, grant_type: "client_credentials"
      }).fetch("access_token")
    end

    def request(method, path, token: nil, body: nil, form: false, query: nil)
      request_headers = {}
      request_headers["Authorization"] = "Bearer #{token}" if token
      if body
        request_headers["Content-Type"] = form ? "application/x-www-form-urlencoded" : "application/json"
      end
      response = translate_transport_errors do
        self.class.public_send(method, path, headers: request_headers, query: query, body: form ? body : body&.to_json)
      end

      return {} if method == :delete && [ 200, 202, 204, 404 ].include?(response.code)
      if response.code == 401 || response.code == 403 || (path == "/auth/token/refresh" && response.code == 400)
        raise ReauthorizationRequired, "Finverse rejected the credentials (HTTP #{response.code})"
      end
      raise ApiError, "Finverse request failed (HTTP #{response.code})" unless response.success?

      result = JSON.parse(response.body, decimal_class: BigDecimal)
      raise ApiError, "Finverse returned invalid data" unless result.is_a?(Hash)
      result
    rescue JSON::ParserError
      raise ApiError, "Finverse returned invalid JSON", cause: nil
    end
end
