# frozen_string_literal: true

class FinverseAccount < ProviderAccount
  SOURCE = "finverse"
  LOOKBACK_DAYS = 14
  AccountDataError = Class.new(Provider::Finverse::ApiError)

  belongs_to :finverse_item

  def self.supported?(record)
    record.dig("account_type", "type") == "DEPOSIT" &&
      !record.values_at("is_parent", "is_closed", "is_excluded").include?(true) &&
      snapshot_currency(record) != "XXX"
  end

  def self.snapshot_currency(record)
    record["account_currency"].presence || record.dig("ledger_balance", "currency") || record.dig("balance", "currency")
  end

  def update_snapshot!(record)
    code = self.class.snapshot_currency(record)
    unless code.is_a?(String) && Money::Currency.new(code).iso_code == code && account_id.present?
      raise AccountDataError, "Finverse returned an invalid deposit account"
    end
    if persisted? && currency != code
      raise AccountDataError, "Finverse changed the currency of a deposit account"
    end

    label = record["account_nickname"].presence || record["account_name"].presence || "Finverse"
    masked_number = record["account_number_masked"].to_s
    last_four = masked_number.last(4) if masked_number.match?(/\d{4}\z/)
    update!(name: [ label, ("••#{last_four}" if last_four) ].compact.join(" "), currency: code)
  rescue Money::Currency::UnknownCurrencyError
    raise AccountDataError, "Finverse returned an unsupported currency", cause: nil
  end

  def link!(target, start_date:)
    target.with_lock do
      with_lock do
        unless target.family_id == finverse_item.family_id && target.status.in?(Account::VISIBLE_STATUSES) &&
               target.accountable_type == "Depository" && target.currency == currency &&
               !target.linked? && !account_provider
          raise AccountDataError, "Select an unlinked deposit account in the same currency"
        end

        latest_existing = target.entries.where(entryable_type: "Transaction").maximum(:date)
        if latest_existing && start_date <= latest_existing
          raise AccountDataError, "The first sync date must be after the last existing transaction"
        end
        if start_date > Time.current.in_time_zone("Asia/Hong_Kong").to_date.tomorrow
          raise AccountDataError, "The first sync date cannot be later than tomorrow"
        end

        update!(sync_start_date: start_date, last_imported_snapshot_at: nil)
        create_account_provider!(account: target)
      end
    end
  end

  def import!(provider:, token:, snapshot:, snapshot_at:, requested_start:)
    raise AccountDataError, "The linked deposit account is missing from Finverse" unless snapshot
    return if last_imported_snapshot_at && snapshot_at <= last_imported_snapshot_at && requested_start.nil?

    target = account
    balance = amount_for(snapshot["ledger_balance"] || snapshot["balance"])
    snapshot_date = snapshot_at.in_time_zone("Asia/Hong_Kong").to_date
    recent_start = last_imported_snapshot_at&.in_time_zone("Asia/Hong_Kong")&.to_date&.-(LOOKBACK_DAYS)
    start = [ sync_start_date, requested_start || recent_start ].compact.max
    transactions = provider.transactions(token, account_id: account_id, since: start)
    entries = transactions.filter_map { |record| transaction_attributes(record, start, snapshot_date) }

    target.with_lock do
      reload
      unless account_provider&.account_id == target.id && target.currency == currency && target.status.in?(Account::VISIBLE_STATUSES)
        raise AccountDataError, "The local account changed during Finverse sync"
      end

      adapter = Account::ProviderImportAdapter.new(target)
      entries.each do |entry|
        if target.entries.where(entryable_type: "Transaction", date: entry[:date], currency: currency, amount: entry[:amount])
                 .where("source IS DISTINCT FROM ?", SOURCE).exists?
          raise AccountDataError, "A Finverse transaction overlaps an existing ledger entry"
        end

        adapter.import_transaction(**entry, source: SOURCE, currency: currency, allow_heuristic_matching: false)
      end

      result = target.set_current_balance(balance, date: snapshot_date, schedule_sync: false)
      raise AccountDataError, "Sure could not record the Finverse balance" unless result.success?
      attributes = { last_imported_snapshot_at: [ last_imported_snapshot_at, snapshot_at ].compact.max }
      attributes[:current_balance] = balance unless result.historical?
      update!(attributes)
    end
  end

  private
    def transaction_attributes(record, start, snapshot_date)
      return if record["is_pending"] == true || record["status"].to_s.upcase == "PENDING"
      return if record["transaction_state"].present? && record["transaction_state"] != "ACTIVE"
      status = record["status"].to_s.upcase
      return if status.in?(%w[CANCELLED CANCELED FAILED REJECTED REVERSED])
      if status.present? && !status.in?(%w[COMPLETED POSTED BOOKED])
        raise AccountDataError, "Finverse returned an unknown transaction status"
      end

      date = Date.iso8601(record.fetch("posted_date"))
      return if start && date < start
      raise AccountDataError, "Finverse returned a transaction newer than its balance snapshot" if date > snapshot_date

      amount = amount_for(record["amount"])
      amount = amount.abs if record["transaction_type"].to_s.upcase == "CREDIT"
      amount = -amount.abs if record["transaction_type"].to_s.upcase == "DEBIT"
      description, merchant = record.values_at("description", "merchant_name").map { |value| value.to_s.strip.presence }
      name = [ merchant, description ].compact.uniq.join(" - ").presence || "Finverse"

      {
        external_id: record.fetch("transaction_id"), date: date, amount: -amount,
        name: name.truncate(255),
        extra: { "finverse" => { "transaction_reference" => record["transaction_reference"] }.compact },
        replace_extra_namespaces: [ SOURCE ]
      }
    rescue KeyError, ArgumentError, TypeError
      raise AccountDataError, "Finverse returned an invalid posted transaction", cause: nil
    end

    def amount_for(payload)
      unless payload.is_a?(Hash) && payload["value"].present? && (payload["currency"].blank? || payload["currency"] == currency)
        raise AccountDataError, "Finverse returned a missing or different-currency amount"
      end

      amount = BigDecimal(payload.fetch("value").to_s, exception: false)
      raise AccountDataError, "Finverse returned an invalid amount" unless amount&.finite?
      amount
    end
end
