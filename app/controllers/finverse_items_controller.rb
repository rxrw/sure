# frozen_string_literal: true

class FinverseItemsController < ApplicationController
  include SafeProviderRedirect

  STATE_KEY = :finverse_oauth_states
  HANDOFF_COOKIE = :finverse_oauth_handoff

  skip_authentication only: :callback
  skip_forgery_protection only: :callback
  before_action :require_admin!, except: :callback
  before_action :require_finverse!, except: %i[callback show]
  before_action :set_item, only: %i[show reconnect sync link destroy]

  def show
    @bank_accounts = @item.finverse_accounts.includes(:account).order(:name)
    @ledger_accounts = Current.user.accessible_accounts.historical.manual
      .where(accountable_type: FinverseAccount::SUPPORTED_ACCOUNTABLE_TYPES)
      .order(:name).select { |account| AccountPolicy.new(Current.user, account).permits?(:write) }
  end

  def connect
    begin_authorization
  end

  def reconnect
    begin_authorization(@item)
  end

  # Finverse Link can redirect with a GET even when form_post is requested.
  # Pass either response through a short-lived encrypted cookie so finish can
  # validate it against the signed-in session, including after a cross-site POST.
  def callback
    state = params[:state]
    code = params[:code]
    identity_id = params[:login_identity_id]
    if state.is_a?(String) && state.match?(/\A[A-Za-z0-9_-]{43}\z/) &&
       (code.nil? || (code.is_a?(String) && code.bytesize <= 1000)) &&
       (identity_id.nil? || (identity_id.is_a?(String) && identity_id.match?(/\A[A-Za-z0-9_-]{1,100}\z/)))
      cookies.encrypted[HANDOFF_COOKIE] = {
        value: { state: state, code: code, login_identity_id: identity_id, error: params[:error].present? }.to_json,
        expires: 2.minutes.from_now, path: finish_finverse_items_path,
        same_site: :lax, httponly: true, secure: request.ssl?
      }
    end

    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
    redirect_to finish_finverse_items_path, status: :see_other
  end

  def finish
    handoff = JSON.parse(cookies.encrypted[HANDOFF_COOKIE].to_s.presence || "{}")
    cookies.delete(HANDOFF_COOKIE, path: finish_finverse_items_path)
    pending = pending_states
    grant = pending.delete(handoff["state"])
    session[STATE_KEY] = pending
    unless grant && grant["session_id"] == Current.session.id && grant["family_id"] == Current.family.id &&
           grant["expires_at"] >= Time.current.to_i && !handoff["error"] && handoff["code"].present?
      Rails.logger.info("[Finverse] No valid session-bound authorization handoff")
      return fail_to_settings(:authorization_failed)
    end

    item = FinverseItem.authorize!(family: Current.family, provider: Provider::Finverse.new,
                                  code: handoff["code"], callback_identity_id: handoff["login_identity_id"],
                                  reconnect_id: grant["item_id"])
    FinverseInitialSyncJob.perform_later(item)
    redirect_to finverse_item_path(item), notice: t("finverse_items.authorized"), status: :see_other
  rescue Provider::Finverse::ApiError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, KeyError, JSON::ParserError => error
    status = error.is_a?(Provider::Finverse::ApiError) ? error.message[/HTTP (\d{3})/, 1] : nil
    Rails.logger.warn("[Finverse] Authorization failed (#{error.class}, HTTP status: #{status || 'unavailable'})")
    fail_to_settings(:authorization_failed)
  end

  def sync
    return fail_to_settings(:reconnect_required) if @item.requires_update?

    start = @item.finverse_accounts.minimum(:sync_start_date) if params[:history] == "1"
    @item.sync_later(window_start_date: start)
    redirect_to finverse_item_path(@item), notice: t("finverse_items.sync_started"), status: :see_other
  end

  def link
    bank_account = @item.finverse_accounts.find(params[:finverse_account_id])
    account = Current.family.accounts.historical.find(params[:account_id])
    return unless require_account_permission!(account, :write, redirect_path: finverse_item_path(@item))

    start_date = Date.iso8601(params[:start_date].to_s) unless bank_account.balance_only?
    bank_account.link!(account, start_date: start_date)
    @item.sync_later
    redirect_to finverse_item_path(@item), notice: t("finverse_items.account_linked"), status: :see_other
  rescue FinverseAccount::AccountDataError, Date::Error, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    key = bank_account&.balance_only? ? "link_balance_failed" : "link_failed"
    redirect_to finverse_item_path(@item), alert: t("finverse_items.#{key}"), status: :see_other
  end

  def destroy
    @item.disconnect!
    redirect_to settings_providers_path, notice: t("finverse_items.disconnected"), status: :see_other
  rescue Provider::Finverse::ApiError, ActiveRecord::RecordInvalid
    fail_to_settings(:disconnect_failed)
  end

  private
    def require_finverse!
      fail_to_settings(:not_configured) unless FinverseItem.available?
    end

    def set_item
      @item = Current.family.finverse_items.find(params[:id])
    end

    def pending_states
      (session[STATE_KEY] || {}).to_h
    end

    def begin_authorization(item = nil)
      state = SecureRandom.urlsafe_base64(32)
      url = Provider::Finverse.new.link_url(user_id: Current.family.id, state: state, login_identity_id: item&.login_identity_id)
      return fail_to_settings(:authorization_failed) unless trusted_provider_url?(url, %w[finverse.net finverse.com])

      states = pending_states.merge(state => {
        "session_id" => Current.session.id, "family_id" => Current.family.id,
        "expires_at" => 15.minutes.from_now.to_i, "item_id" => item&.id
      })
      session[STATE_KEY] = states.to_a.last(4).to_h
      response.headers["Cache-Control"] = "no-store"
      response.headers["Referrer-Policy"] = "no-referrer"
      # A Finverse Link URL contains a bearer token. Avoid redirect instrumentation.
      response.headers["Location"] = url
      head :see_other
    rescue Provider::Finverse::ApiError, KeyError
      fail_to_settings(:authorization_failed)
    end

    def fail_to_settings(key)
      redirect_to settings_providers_path, alert: t("finverse_items.#{key}"), status: :see_other
    end
end
