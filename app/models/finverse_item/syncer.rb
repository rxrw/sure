# frozen_string_literal: true

class FinverseItem::Syncer < ProviderItem::Syncer
  private
    # Finish balance jobs for successful accounts even if another account failed.
    def requires_complete_transactions? = !provider_item.any_accounts_processed?

    def credentials_error?(error)
      error.is_a?(Provider::Finverse::ReauthorizationRequired)
    end
end
