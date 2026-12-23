# frozen_string_literal: true

class FinverseItem < ProviderItem
  include Encryptable

  encrypts :access_token, :refresh_token

  belongs_to :family
  has_many :finverse_accounts, dependent: :destroy
  has_many :accounts, through: :finverse_accounts

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  scope :ordered, -> { order(created_at: :desc) }
  scope :active, -> { all }
  scope :syncable, -> { FinverseItem.available? ? where(status: :good) : none }

  def self.available?
    Rails.application.config.app_mode.self_hosted? && Provider::Finverse.configured? && encryption_ready?
  end

  def self.data_ready?(identity)
    identity["status"].in?(%w[DATA_RETRIEVAL_COMPLETE DATA_RETRIEVAL_PARTIALLY_SUCCESSFUL DATA_AVAILABLE]) &&
      identity["last_success"].present?
  end

  def provider = @provider ||= Provider::Finverse.new
  def credentials_configured? = self.class.available?
  def credentials_update_required? = requires_update?
  def institution_display_name = name

  def self.authorize!(family:, provider:, code:, callback_identity_id:, reconnect_id:)
    tokens = provider.exchange_code(code)
    identity_id = tokens.fetch("login_identity_id")
    raise Provider::Finverse::ApiError, "Finverse returned no bank connection" if identity_id.blank?

    if callback_identity_id && callback_identity_id != identity_id
      raise Provider::Finverse::ApiError, "Finverse callback and grant refer to different bank connections"
    end

    # Finverse returns its own user ID. The session-bound OAuth state already
    # establishes the Sure family, and the grant must match Finverse's identity.
    identity = provider.identity(tokens.fetch("access_token"))
    unless identity["login_identity_id"] == identity_id
      raise Provider::Finverse::ApiError, "Finverse authorized a different bank connection"
    end

    family.with_lock do
      item = if reconnect_id
        family.finverse_items.find(reconnect_id).tap do |existing|
          unless existing.login_identity_id == identity_id
            raise Provider::Finverse::ApiError, "Finverse returned a different bank connection"
          end
        end
      else
        family.finverse_items.find_or_initialize_by(login_identity_id: identity_id)
      end
      item.name ||= "Finverse"
      item.save_tokens!(tokens)
      item
    end
  end

  def save_tokens!(tokens)
    new_access_token = tokens.fetch("access_token")
    new_refresh_token = tokens.fetch("refresh_token")
    expires_in = Integer(tokens.fetch("expires_in"))
    if new_access_token.blank? || new_refresh_token.blank? || expires_in <= 0
      raise Provider::Finverse::ApiError, "Finverse returned invalid access credentials"
    end

    update!(
      access_token: new_access_token,
      refresh_token: new_refresh_token,
      token_expires_at: Time.current + expires_in.seconds,
      status: :good
    )
  end

  def fresh_access_token
    with_lock do
      if token_expires_at <= 1.minute.from_now
        tokens = provider.renew_token(refresh_token)
        unless tokens["login_identity_id"] == login_identity_id
          raise Provider::Finverse::ApiError, "Finverse renewed a different bank connection"
        end
        save_tokens!(tokens)
      end
      access_token
    end
  end

  def import_latest_finverse_data(sync_start_date: nil)
    raise Provider::Finverse::ApiError, "Finverse is not configured" unless credentials_configured?

    @sync_token = fresh_access_token
    identity = provider.identity(@sync_token)
    if identity["login_identity_id"] != login_identity_id
      raise Provider::Finverse::ApiError, "Finverse returned a different bank connection"
    end
    if consent_expired?(identity)
      raise Provider::Finverse::ReauthorizationRequired, "Finverse consent has expired"
    end

    unless self.class.data_ready?(identity)
      return { success: false, error: I18n.t("finverse_items.syncer.data_waiting") }
    end

    @snapshot_at = Time.iso8601(identity.fetch("last_success"))
    @sync_start_date = sync_start_date
    @transaction_health = identity.dig("product_status", "online_transactions", "status")
    @transactions_not_found = @transaction_health == "WARNING" &&
      identity.dig("product_status", "online_transactions", "status_details") == "ONLINE_TRANSACTIONS_NOT_FOUND"
    result = provider.accounts(@sync_token)
    @snapshots = result.fetch("accounts", []).select { |record| FinverseAccount.supported?(record) }.index_by { |record| record.fetch("account_id") }
    bank = result.dig("institution", "institution_name").presence
    FinverseItem.transaction do
      update!(institution_id: identity["institution_id"], name: bank || name, status: :good)
      @snapshots.each_value do |record|
        finverse_accounts.find_or_initialize_by(account_id: record.fetch("account_id")).update_snapshot!(record)
      end
    end
    { success: true }
  rescue Provider::Finverse::ReauthorizationRequired
    update!(status: :requires_update)
    raise
  end

  def process_accounts
    @processed_account_ids = []
    finverse_accounts.joins(:account).merge(Account.visible).includes(:account).map do |provider_account|
      if !provider_account.balance_only? && @transaction_health.present? && @transaction_health != "SUCCESS" && !@transactions_not_found
        raise Provider::Finverse::ApiError, "Finverse has not confirmed transaction data is ready"
      end

      provider_account.import!(
        provider: provider, token: @sync_token, snapshot: @snapshots[provider_account.account_id],
        snapshot_at: @snapshot_at, requested_start: @sync_start_date,
        expect_empty_transactions: @transactions_not_found && !provider_account.balance_only?
      )
      @processed_account_ids << provider_account.account.id
      { success: true }
    rescue Provider::Finverse::ReauthorizationRequired
      update!(status: :requires_update)
      raise
    rescue Provider::Finverse::ApiError, ActiveRecord::RecordInvalid => error
      DebugLogEntry.capture(category: "provider_sync_error", level: "error", message: "Finverse account sync failed",
                            source: self.class.name, provider_key: "finverse", family: family,
                            account_provider: provider_account.account_provider,
                            metadata: { error_class: error.class.name, error: error.is_a?(Provider::Finverse::ApiError) ? error.message : "validation failed" })
      { success: false }
    end
  end

  def any_accounts_processed? = @processed_account_ids.present?

  def schedule_account_syncs(parent_sync:, window_start_date:, window_end_date:)
    accounts.visible.where(id: @processed_account_ids).map do |account|
      account.sync_later(parent_sync: parent_sync, window_start_date: window_start_date, window_end_date: window_end_date)
      { success: true }
    end
  end

  def disconnect!
    provider.unlink(fresh_access_token)
    with_lock do
      results = unlink_all!
      raise Provider::Finverse::ApiError, "Sure could not detach all accounts" if results.any? { |result| result[:error].present? }
      destroy!
    end
  end

  private
    def consent_expired?(identity)
      return true if identity["status"].in?(%w[UNLINKED UNLINK_SUCCEEDED])

      expiry = identity["permissions_expiry_date"]
      # Finverse can return the grant timestamp when it has no distinct expiry.
      return false if expiry.blank? || expiry == identity["permissions_grant_date"]

      Time.iso8601(expiry) <= Time.current
    end
end
