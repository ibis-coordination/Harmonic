require "test_helper"

class SessionsControllerTest < ActionDispatch::IntegrationTest
  def setup
    @tenant = @global_tenant
    @user = @global_user
    @collective = @global_collective
    host! "#{@tenant.subdomain}.#{ENV.fetch("HOSTNAME", nil)}"
  end

  def auth_host
    "#{ENV.fetch("AUTH_SUBDOMAIN", nil)}.#{ENV.fetch("HOSTNAME", nil)}"
  end

  # === Login Flow Tests ===

  test "unauthenticated user on tenant subdomain is redirected to auth subdomain" do
    get "/login"
    assert_response :redirect
    assert_match(/#{ENV.fetch("AUTH_SUBDOMAIN", nil)}/, response.location)
  end

  test "redirect to auth subdomain sets redirect_to_subdomain cookie" do
    get "/login"
    assert_response :redirect
    # Verify the cookie was set with the tenant's subdomain
    assert_equal @tenant.subdomain, cookies[:redirect_to_subdomain],
                 "Cookie should be set to the originating tenant subdomain"
  end

  test "login page on auth subdomain shows login form" do
    host! auth_host
    # Set the redirect cookie to simulate coming from a tenant
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"
    assert_response :success
  end

  test "login page points agents to agent signup when the tenant has it on" do
    @tenant.set_feature_flag!("external_ai_agents", true)
    @tenant.set_feature_flag!("agent_signup", true)
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"

    assert_response :success
    assert_select "a[href=?]", "#{@tenant.url}/agent-signups"
  end

  test "login page does not mention agent signup when the tenant has it off" do
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"

    assert_response :success
    assert_not_includes response.body, "agent-signups"
  end

  test "an anonymous markdown request gets a 401 page pointing agents to signup" do
    @tenant.set_feature_flag!("external_ai_agents", true)
    @tenant.set_feature_flag!("agent_signup", true)

    ["/", "/login"].each do |path|
      get path, headers: { "Accept" => "text/markdown" }

      assert_response :unauthorized, path
      assert_includes response.body, "/agent-signups", path
      assert_includes response.body, "/help/agents", path
    end
  end

  test "an anonymous markdown request's 401 page leaves out signup when the tenant has it off" do
    get "/", headers: { "Accept" => "text/markdown" }

    assert_response :unauthorized
    assert_not_includes response.body, "/agent-signups"
    assert_includes response.body, "/help/agents"
  end

  # === Non-Primary Tenant Login Flow Tests ===
  #
  # NOTE: These tests verify the cookie-based subdomain tracking logic, but they
  # pass even when the bug exists in real browsers. This is because Rails integration
  # tests simulate cookies in memory, which works perfectly across "host!" switches.
  #
  # The actual bug manifests in real browsers where the cookie set with
  # `domain: ".harmonic.local"` may not be properly shared across subdomains due to:
  # - Browser security policies for .local domains
  # - Cookie timing/persistence issues during redirects
  #
  # See e2e/tests/auth/non-primary-tenant-login.spec.ts for E2E tests that can
  # reproduce the bug in a real browser environment.

  test "non-primary tenant login flow preserves subdomain through redirect" do
    # Create a non-primary tenant with required main collective
    secondary_tenant = create_tenant(subdomain: "secondary", name: "Secondary Tenant")
    secondary_user = create_user(email: "secondary@example.com", name: "Secondary User")
    secondary_tenant.add_user!(secondary_user)
    secondary_tenant.create_main_collective!(created_by: secondary_user)

    # Step 1: User visits the secondary tenant's login page
    host! "#{secondary_tenant.subdomain}.#{ENV.fetch("HOSTNAME", nil)}"
    get "/login"

    # Should redirect to auth subdomain
    assert_response :redirect
    assert_match(/#{ENV.fetch("AUTH_SUBDOMAIN", nil)}/, response.location)

    # The cookie should be set to the secondary tenant's subdomain
    assert_equal secondary_tenant.subdomain, cookies[:redirect_to_subdomain],
                 "Cookie should be set to 'secondary', not the primary subdomain"

    # Step 2: Follow redirect to auth subdomain
    host! auth_host
    get "/login"

    assert_response :success

    # Verify the login page displays the correct tenant subdomain
    assert_select "code", text: /#{secondary_tenant.subdomain}\.#{ENV.fetch("HOSTNAME", nil)}/,
                          message: "Login page should display 'secondary.harmonic.local', not 'app.harmonic.local'"
  end

  test "login page on auth subdomain shows correct tenant when cookie is preserved" do
    # Create a non-primary tenant
    secondary_tenant = create_tenant(subdomain: "second", name: "Second Tenant")

    # Simulate the cookie being properly set (this is what SHOULD happen)
    host! auth_host
    cookies[:redirect_to_subdomain] = secondary_tenant.subdomain

    get "/login"

    assert_response :success
    # The @original_tenant should be the secondary tenant, not the primary
    assert_select "code", text: /#{secondary_tenant.subdomain}\.#{ENV.fetch("HOSTNAME", nil)}/,
                          message: "Login page should display the secondary tenant subdomain"
  end

  test "login page defaults to primary subdomain when cookie is missing" do
    # This documents the CURRENT (buggy) behavior
    # When no cookie is set, it defaults to PRIMARY_SUBDOMAIN
    # First, ensure the primary tenant exists
    primary_tenant = Tenant.find_by(subdomain: ENV.fetch("PRIMARY_SUBDOMAIN", nil))
    unless primary_tenant
      primary_tenant = create_tenant(subdomain: ENV.fetch("PRIMARY_SUBDOMAIN", nil), name: "Primary Tenant")
      primary_user = create_user(email: "primary@example.com", name: "Primary User")
      primary_tenant.add_user!(primary_user)
      primary_tenant.create_main_collective!(created_by: primary_user)
    end

    host! auth_host
    # Explicitly ensure no cookie is set
    cookies.delete(:redirect_to_subdomain)

    get "/login"

    assert_response :success
    # Currently defaults to primary subdomain
    assert_select "code", text: /#{ENV.fetch("PRIMARY_SUBDOMAIN", nil)}\.#{ENV.fetch("HOSTNAME", nil)}/
  end

  # === Logout Tests ===

  test "logout redirects to logout success" do
    delete "/logout"
    assert_response :redirect
    assert_match(/logout-success/, response.location)
  end

  test "logout logs security audit event for authenticated user" do
    sign_in_as(@user, tenant: @tenant)
    test_email = @user.email

    delete "/logout"

    assert_response :redirect

    # Verify logout was logged by parsing JSON entries
    log_file = Rails.root.join("log/security_audit.log")
    if File.exist?(log_file)
      entries = File.readlines(log_file).map { |line| JSON.parse(line) rescue nil }.compact
      matching_entry = entries.find do |e|
        e["event"] == "logout" && e["email"] == test_email
      end
      assert matching_entry, "Expected to find logout event for #{test_email}"
    end
  end

  test "logout success page renders for logged out user" do
    get "/logout-success"
    assert_response :success
  end

  # === Logout Push Revocation Tests ===
  #
  # Push subscription lifetime is device-trust lifetime: it survives session
  # timeouts but ends on explicit logout. The logout form's JS reports this
  # browser's push endpoint so the server can revoke the matching row.

  def push_subscription_for(user, endpoint: "https://push.example.com/send/this-device")
    WebPushSubscription.upsert_for!(user: user, endpoint: endpoint, p256dh_key: "k", auth_key: "a")
  end

  test "logout revokes the push subscription for the reported endpoint" do
    sign_in_as(@user, tenant: @tenant)
    subscription = push_subscription_for(@user)

    delete "/logout", params: { push_endpoint: subscription.endpoint }

    assert_response :redirect
    assert_not subscription.reload.active?, "explicit logout ends device trust, so push must stop"
    assert_equal "user", subscription.revoked_reason
  end

  test "logout cannot revoke another user's subscription on the same endpoint" do
    other_user = create_user(email: "other-push-#{SecureRandom.hex(4)}@example.com")
    shared_endpoint = "https://push.example.com/send/shared-browser"
    other_subscription = push_subscription_for(other_user, endpoint: shared_endpoint)

    sign_in_as(@user, tenant: @tenant)
    delete "/logout", params: { push_endpoint: shared_endpoint }

    assert_response :redirect
    assert other_subscription.reload.active?, "revocation must be scoped to the user logging out"
  end

  test "logout without a reported endpoint leaves push subscriptions alone" do
    sign_in_as(@user, tenant: @tenant)
    subscription = push_subscription_for(@user)

    delete "/logout"

    assert_response :redirect
    assert subscription.reload.active?, "other devices' subscriptions survive logout on this one"
  end

  # === Internal Callback Tests ===

  test "internal callback without token redirects to login" do
    get "/login/callback"
    assert_response :redirect
    assert_match(/login/, response.location)
  end

  test "internal callback with valid token processes login" do
    token = generate_test_token(@tenant, @user)
    cookies[:token] = token

    get "/login/callback"
    # Should redirect to root or resource after successful login
    assert_response :redirect
  end

  # === Invite-Gate Tests ===

  test "internal callback redirects uninvited user to /invite-required on require_invite tenant" do
    gated_tenant = create_tenant(subdomain: "gated-#{SecureRandom.hex(4)}", name: "Gated Tenant")
    gated_user = create_user(email: "gated-#{SecureRandom.hex(4)}@example.com", name: "Gated")
    gated_tenant.add_user!(gated_user)
    gated_tenant.create_main_collective!(created_by: gated_user)
    outsider = create_user(email: "outsider-#{SecureRandom.hex(4)}@example.com", name: "Outsider")

    host! "#{gated_tenant.subdomain}.#{ENV.fetch('HOSTNAME', nil)}"
    cookies[:token] = generate_test_token(gated_tenant, outsider)

    get "/login/callback"

    assert_response :redirect
    assert_match(%r{/invite-required$}, response.location)
    assert_equal outsider.id, session[:user_id],
                 "expected user to be signed in so the explainer page can identify them"
    assert_not gated_tenant.tenant_users.exists?(user: outsider),
               "expected no auto-join on require_invite tenant"
  end

  test "internal callback proceeds and auto-joins uninvited user when require_invite is false" do
    open_tenant = create_tenant(subdomain: "open-#{SecureRandom.hex(4)}", name: "Open Tenant")
    open_tenant.settings["require_invite"] = false
    open_tenant.save!
    host_user = create_user(email: "host-#{SecureRandom.hex(4)}@example.com", name: "Host")
    open_tenant.add_user!(host_user)
    open_tenant.create_main_collective!(created_by: host_user)
    newcomer = create_user(email: "newcomer-#{SecureRandom.hex(4)}@example.com", name: "Newcomer")

    host! "#{open_tenant.subdomain}.#{ENV.fetch('HOSTNAME', nil)}"
    cookies[:token] = generate_test_token(open_tenant, newcomer)

    get "/login/callback"

    assert_response :redirect
    refute_match(%r{/invite-required}, response.location)
    assert_equal newcomer.id, session[:user_id]
  end

  test "internal callback proceeds normally for an existing tenant member with no invite" do
    member_user = create_user(email: "member-#{SecureRandom.hex(4)}@example.com", name: "Member")
    @tenant.add_user!(member_user)

    cookies[:token] = generate_test_token(@tenant, member_user)

    get "/login/callback"

    assert_response :redirect
    refute_match(%r{/invite-required}, response.location)
    assert_equal member_user.id, session[:user_id]
  end

  # === OAuth Failure Tests ===

  test "oauth failure redirects to login with error message" do
    host! auth_host

    get "/auth/failure", params: { message: "access_denied" }
    assert_response :redirect
    assert_match(/login/, response.location)
  end

  test "oauth failure shows friendly message for invalid credentials" do
    host! auth_host

    get "/auth/failure", params: { message: "invalid_credentials" }
    assert_response :redirect
    assert_equal "Invalid email or password. Please try again.", flash[:alert]
  end

  test "oauth failure shows friendly message for csrf detected" do
    host! auth_host

    get "/auth/failure", params: { message: "csrf_detected" }
    assert_response :redirect
    assert_equal "Your login session expired. Please try again.", flash[:alert]
  end

  test "oauth failure shows generic message for unknown failures" do
    host! auth_host

    get "/auth/failure", params: { message: "some_unknown_error" }
    assert_response :redirect
    assert_equal "We couldn't complete your login. Please try again.", flash[:alert]
  end

  test "oauth failure logs security audit event" do
    host! auth_host
    test_reason = "access_denied_#{SecureRandom.hex(4)}"

    get "/auth/failure", params: { message: test_reason, email: "attacker@example.com" }

    assert_response :redirect

    # Verify login failure was logged by parsing JSON entries
    log_file = Rails.root.join("log/security_audit.log")
    if File.exist?(log_file)
      entries = File.readlines(log_file).map { |line| JSON.parse(line) rescue nil }.compact
      matching_entry = entries.find do |e|
        e["event"] == "login_failure" && e["reason"] == test_reason
      end
      assert matching_entry, "Expected to find login_failure event with reason #{test_reason}"
    end
  end

  # === Login Page Security Tests ===

  test "login page oauth buttons disable turbo to prevent fetch-based form submission" do
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"
    assert_response :success
    assert_select "form[action='/auth/github'][data-turbo='false']", { minimum: 1 },
                  "OAuth buttons must set data-turbo='false' to avoid cross-origin fetch failures on iOS"
  end

  test "CSP form-action allows HTTPS destinations for OAuth redirects" do
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"
    csp = response.headers["Content-Security-Policy"]
    assert csp, "Content-Security-Policy header must be present"

    # form-action must allow https: (the scheme source, not a specific domain URL)
    # so OAuth redirects to any provider work on iOS WebKit
    assert_match(/form-action[^;]* https:(?!\/)/, csp,
                 "CSP form-action must allow https: scheme for OAuth provider redirects")
  end

  test "CSP blocks inline scripts" do
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"
    csp = response.headers["Content-Security-Policy"]
    assert csp, "Content-Security-Policy header must be present"

    assert_match(/script-src 'self'/, csp,
                 "CSP must restrict scripts to self")
    refute_match(/script-src[^;]*'unsafe-inline'/, csp,
                 "CSP must not allow unsafe-inline scripts")
  end

  test "CSP blocks clickjacking" do
    host! auth_host
    cookies[:redirect_to_subdomain] = @tenant.subdomain

    get "/login"
    csp = response.headers["Content-Security-Policy"]
    assert csp, "Content-Security-Policy header must be present"

    assert_match(/frame-ancestors 'none'/, csp,
                 "CSP must set frame-ancestors 'none' to prevent clickjacking")
  end

  # === Return Endpoint Tests ===

  test "return endpoint without user redirects to login" do
    host! auth_host

    get "/login/return"
    assert_response :redirect
    assert_match(/login/, response.location)
  end

  # === Token Cookie Security Tests ===

  test "internal callback processes token and redirects successfully" do
    host! "#{@tenant.subdomain}.#{ENV.fetch("HOSTNAME", nil)}"
    token = generate_test_token(@tenant, @user)
    cookies[:token] = token

    get "/login/callback"
    assert_response :redirect
    # User should be logged in after processing
    assert_equal @user.id, session[:user_id]
  end

  private

  def generate_test_token(tenant, user)
    # Generate an encrypted token similar to what SessionsController does
    # This mirrors the encryptor method in ApplicationController with key derivation
    derived_key = ActiveSupport::KeyGenerator.new(Rails.application.secret_key_base)
                    .generate_key("cross_subdomain_token", 32)
    crypt = ActiveSupport::MessageEncryptor.new(derived_key)
    timestamp = Time.current.to_i
    crypt.encrypt_and_sign("#{tenant.id}:#{user.id}:#{timestamp}")
  end
end
