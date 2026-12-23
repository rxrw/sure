# frozen_string_literal: true

class FinverseInitialSyncJob < ApplicationJob
  RETRY_DELAY = 10.seconds
  MAX_ATTEMPTS = 12

  def perform(item, attempts_remaining: MAX_ATTEMPTS)
    return unless item.credentials_configured?

    if attempts_remaining.positive? && !FinverseItem.data_ready?(item.provider.identity(item.fresh_access_token))
      self.class.set(wait: RETRY_DELAY).perform_later(item, attempts_remaining: attempts_remaining - 1)
    else
      item.sync_later
    end
  rescue Provider::Finverse::ApiError
    # The regular sync records actionable credential and data errors.
    item.sync_later
  end
end
