# frozen_string_literal: true

class Provider::FinverseAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("FinverseAccount", self)
  declares_connection key: "finverse", name: "Finverse", panel: true,
                      metadata: { region: "HK", kinds: %w[Bank], maturity: :alpha, domain: "finverse.com", logo_text: "FV" },
                      lists: {
                        accounts_index: ->(items) { items.ordered.includes(:accounts) },
                        settings_page: ->(items) { items.ordered.select(:id, :name, :status) }
                      }

  def self.supported_account_types
    FinverseAccount::SUPPORTED_ACCOUNTABLE_TYPES
  end

  def provider_name = "finverse"
  def item = provider_account.finverse_item
  def institution_name = item.name
  def institution_domain = nil
  def institution_url = nil
  def institution_color = nil
  def sync_path = Rails.application.routes.url_helpers.sync_finverse_item_path(item)
end
