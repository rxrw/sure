class Rule::ConditionFilter::TransactionDate < Rule::ConditionFilter
  def self.parse_date(value)
    return unless DatabaseTextValidator.acceptable?(value)
    return unless value&.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/)

    date = Date.iso8601(value, Date::GREGORIAN)
    date if date.year.positive?
  rescue Date::Error
    nil
  end

  def type
    "date"
  end

  def label
    I18n.t("rules.condition_filters.transaction_date.label")
  end

  def prepare(scope)
    scope.with_entry
  end

  def apply(scope, operator, value)
    date = self.class.parse_date(value)
    return scope.none unless date

    scope.where(build_sanitized_where_condition("entries.date", operator, date))
  end
end
