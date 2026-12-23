require "test_helper"

class FinverseItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    @provider = mock
    Provider::Finverse.stubs(:new).returns(@provider)
    FinverseItem.stubs(:available?).returns(true)
  end

  test "a matching query callback is exchanged once and saved under the current family" do
    @provider.expects(:link_url).with { |user_id:, state:, login_identity_id:|
      user_id == @user.family_id && state.length == 43 && login_identity_id.nil?
    }.returns("https://link.prod.finverse.net/onboarding")
    post connect_finverse_items_url
    assert_response :see_other
    state = request.session[FinverseItemsController::STATE_KEY].keys.first

    @provider.expects(:exchange_code).with("valid-code").once.returns(
      "login_identity_id" => "finverse-id", "access_token" => "test-access",
      "refresh_token" => "test-refresh", "expires_in" => 3600
    )
    @provider.expects(:identity).with("test-access").returns("login_identity_id" => "finverse-id", "user_id" => "finverse-owned-user-id")
    get callback_finverse_items_url, params: { state: state, code: "valid-code", login_identity_id: "finverse-id" }
    assert_redirected_to finish_finverse_items_url
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal "no-referrer", response.headers["Referrer-Policy"]
    assert_difference -> { @user.family.finverse_items.count } do
      follow_redirect!
    end
    item = @user.family.finverse_items.last
    assert_redirected_to finverse_item_url(item)
    assert_equal "test-access", item.access_token
    assert_not_includes item.ciphertext_for(:access_token), "test-access"

    post callback_finverse_items_url, params: { state: state, code: "valid-code" }
    follow_redirect!
    assert_redirected_to settings_providers_url
  end

  test "a callback cannot bind a different bank connection from the one in its grant" do
    @provider.expects(:link_url).returns("https://link.prod.finverse.net/onboarding")
    post connect_finverse_items_url
    state = request.session[FinverseItemsController::STATE_KEY].keys.first

    @provider.expects(:exchange_code).with("valid-code").returns("login_identity_id" => "finverse-id")
    @provider.expects(:identity).never
    get callback_finverse_items_url, params: { state: state, code: "valid-code", login_identity_id: "other-identity" }

    assert_no_difference -> { @user.family.finverse_items.count } do
      follow_redirect!
    end
    assert_redirected_to settings_providers_url
  end

  test "an authorization from another browser cannot be exchanged" do
    @provider.expects(:exchange_code).never
    post callback_finverse_items_url, params: { state: "A" * 43, code: "foreign" }
    follow_redirect!
    assert_redirected_to settings_providers_url
  end

  test "bank sync renders Finverse and shows an account mapping form" do
    ensure_tailwind_build
    item = @user.family.finverse_items.create!(login_identity_id: "finverse-id", name: "Test bank",
      access_token: "test-token", refresh_token: "test-refresh", token_expires_at: 1.hour.from_now)
    provider_account = item.finverse_accounts.create!(account_id: "deposit", currency: "USD", name: "Deposit")

    get settings_providers_url
    assert_response :success
    assert_select "[data-provider-key=finverse], a[href*='finverse']", minimum: 1

    get finverse_item_url(item)
    assert_response :success
    assert_select "form[action=?]", link_finverse_item_path(item) do
      assert_select "input[name=finverse_account_id][value=?]", provider_account.id
      assert_select "select[name=account_id]"
      assert_select "input[name=start_date][type=date]"
    end
  end

  test "the consent redirect blocks lookalike hosts" do
    @provider.expects(:link_url).returns("https://finverse.net.example.test/authorize")
    post connect_finverse_items_url
    assert_redirected_to settings_providers_url
  end
end
