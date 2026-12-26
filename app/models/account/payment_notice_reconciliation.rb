class Account::PaymentNoticeReconciliation
  SOURCE = "openclaw-finance"
  REFERENCE = /\A(?:notice:payment:[a-f0-9]{64}|[0-9]{16,40})\z/
  POSTING_WINDOW = 3.days
  GENERIC_NAMES = %w[银行消费 银行卡消费 信用卡消费 消费 付款 支付 微信支付 支付宝 finverse].freeze

  class AmbiguousMatch < StandardError; end

  def self.notice?(entry)
    entry.source == SOURCE && REFERENCE.match?(entry.external_id.to_s) &&
      entry.notes.to_s.lines.any? { |line| line.start_with?("支付通知汇总｜") }
  end

  def initialize(account)
    @transactions = account.entries.where(entryable_type: "Transaction")
  end

  # Both entry points call this object while holding the same account row lock.
  def link_bank_transaction(bank, currency:)
    external_id = bank.fetch(:external_id)
    return false if @transactions.exists?(source: FinverseAccount::SOURCE, external_id: external_id)

    notices = @transactions.where(source: SOURCE)
    entry = notices.joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
      .find_by("transactions.extra -> 'finverse' ->> 'transaction_id' = ?", external_id.to_s)

    if entry && (entry.amount != bank.fetch(:amount) || entry.currency != currency)
      raise AmbiguousMatch, "The bank changed the amount or currency of a linked payment"
    end

    date = bank.fetch(:date)
    unless entry
      candidates = candidates_for(notices, amount: bank.fetch(:amount), currency: currency, dates: (date - POSTING_WINDOW)..date)
        .select { |candidate| unlinked_notice?(candidate) }
      entry = unique_match(candidates) { |notice| same_merchant?(notice.name, bank.fetch(:name)) }
      if entry.nil? && candidates.any?
        raise AmbiguousMatch, "A payment notice with the same amount needs bank confirmation"
      end
    end
    return false unless entry

    metadata = bank.fetch(:extra).fetch(FinverseAccount::SOURCE).merge(
      "transaction_id" => external_id.to_s, "posted_date" => date.iso8601, "name" => bank.fetch(:name)
    )
    transaction = entry.transaction
    transaction.update!(extra: (transaction.extra || {}).merge(FinverseAccount::SOURCE => metadata))
    true
  end

  def claim_bank_entry(notice)
    return unless notice.valid?

    date = notice.date
    banks = @transactions.where(source: FinverseAccount::SOURCE)
    candidates = candidates_for(banks, amount: notice.amount, currency: notice.currency, dates: date..(date + POSTING_WINDOW))
    bank = unique_match(candidates) do |entry|
      entry.external_id.present? && same_merchant?(notice.name, entry.name)
    end
    unless bank
      if candidates.any?
        raise AmbiguousMatch, "A bank entry with the same amount needs payment confirmation"
      end
      return
    end
    if bank.protected_from_sync? || bank.reconciled_at.present?
      raise AmbiguousMatch, "The matching bank entry is protected from automatic edits"
    end

    bank_transaction = bank.transaction
    notice_transaction = notice.transaction
    extra = bank_transaction.extra || {}
    bank.assign_attributes(source: notice.source, external_id: notice.external_id, name: notice.name, date: notice.date,
      notes: [ notice.notes, bank.notes.presence ].compact.uniq.join("\n"), entryable_attributes: {
        id: bank_transaction.id,
        category_id: bank_transaction.category_id || notice_transaction.category_id,
        merchant_id: bank_transaction.merchant_id || notice_transaction.merchant_id,
        tag_ids: bank_transaction.tag_ids | notice_transaction.tag_ids,
        extra: extra.merge(FinverseAccount::SOURCE => (extra[FinverseAccount::SOURCE] || {}).merge(
          "transaction_id" => bank.external_id, "posted_date" => bank.date.iso8601, "name" => bank.name
        ))
      })
    bank
  end

  private

    def candidates_for(scope, amount:, currency:, dates:)
      scope.where(amount: amount, currency: currency, date: dates, excluded: false, parent_entry_id: nil)
        .includes(:entryable).select do |entry|
          transaction = entry.transaction
          !entry.split_parent? && transaction.kind == "standard" && !transaction.pending? &&
            !transaction.refund_linked? && !transaction.transfer
        end
    end

    def unique_match(candidates, &matches_payment)
      matches = candidates.select(&matches_payment)
      raise AmbiguousMatch, "Multiple ledger entries match the same payment" if matches.many?

      matches.first
    end

    def unlinked_notice?(entry)
      self.class.notice?(entry) && entry.transaction.extra&.dig(FinverseAccount::SOURCE, "transaction_id").blank?
    end

    def same_merchant?(notice_name, bank_name)
      notice = normalize_name(notice_name.to_s.split(/[,，]/, 2).first)
      return false if notice.size < 2 || notice.match?(/\A\p{N}+\z/) || GENERIC_NAMES.include?(notice)

      bank_name.to_s.split(" - ").any? { |name| normalize_name(name) == notice }
    end

    def normalize_name(name)
      name.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^\p{L}\p{N}]/, "")
    end
end
