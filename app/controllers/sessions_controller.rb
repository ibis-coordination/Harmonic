# typed: false

# NOTE - We have to do some redirecting to use the same OAuth providers across different tenant subdomains.
# The way we do this is by having a single designated auth subdomain that is registered with OAuth providers,
# then all tenants redirect to that one auth subdomain to authenticate, and once authenticated, the user is
# redirected back to the original tenant subdomain with a token cookie that can be used to log in with the tenant.
class SessionsController < ApplicationController
  include PendingAgentSignupStash

  before_action :set_auth_sidebar, only: [:new, :logout_success]
  skip_forgery_protection only: :oauth_callback

  # <login>
  # Step 1: direct user to auth domain login page where they can authenticate with OAuth provider
  def new
    if current_user && request.subdomain != auth_subdomain
      # user is already logged in. nothing to do.
      redirect_to root_path
    elsif current_user && request.subdomain == auth_subdomain
      # The auth subdomain should never retain a user session.
      session.delete(:user_id)
      raise 'Unexpected error. User should not be logged in on the auth domain.'
    elsif request.subdomain == auth_subdomain
      # user is not logged in and is currently on the auth domain
      # so we show the login page and display the original tenant subdomain
      @page_title = 'Login | Harmonic'
      cookies[:redirect_to_subdomain] ||= ENV['PRIMARY_SUBDOMAIN']
      @original_tenant = original_tenant
      @redirect_to_resource = cookies[:redirect_to_resource]
      @collective_invite_code = cookies[:collective_invite_code]
    elsif request.format.md?
      # The login page is browser-only; tell a markdown caller how else to get in.
      render "shared/401", status: :unauthorized
    else
      # user is on the tenant subdomain and is not logged in
      # so we redirect them to the auth domain
      redirect_to_auth_domain
    end
  end

  # Step 2: OAuth provider redirects back to auth domain callback URL
  def oauth_callback
    # This is the callback from the OAuth provider to the auth domain.
    return redirect_to root_path if request.subdomain != auth_subdomain
    if original_tenant.valid_auth_provider?(request.env['omniauth.auth'].provider)
      # Pass tenant so find_or_create_from_auth can send the signup
      # confirmation email with the correct subdomain in the link. The
      # auto-send fires only on identity-provider signup (colocated with
      # User.create! inside that method) and never again — subsequent
      # confirmation emails come from the explicit resend button on /activate.
      identity = OauthIdentity.find_or_create_from_auth(request.env['omniauth.auth'], tenant: original_tenant)

      # Check if user is suspended
      if identity.user.suspended?
        SecurityAuditLog.log_suspended_login_attempt(user: identity.user, ip: request.remote_ip)
        redirect_to '/login', alert: 'Your account has been suspended. Please contact an administrator.'
        return
      end

      # Challenge for the second factor regardless of provider. An external
      # OAuth provider attests the user's identity with *its* credentials,
      # but a require_2fa tenant's policy shouldn't be bypassable by picking
      # the login method that skips the prompt — a compromised GitHub session
      # would otherwise walk straight in.
      omni_auth_identity = identity.user.omni_auth_identity
      if omni_auth_identity&.otp_enabled
        # Redirect to 2FA verification instead of completing login
        session[:pending_2fa_identity_id] = omni_auth_identity.id
        session[:pending_2fa_started_at] = Time.current.to_i
        redirect_to '/login/verify-2fa'
        return
      end

      session[:user_id] = identity.user.id
      session[:logged_in_at] = Time.current.to_i
      session[:last_activity_at] = Time.current.to_i
      # No refresh token issued on the no-2FA path. Refresh tokens encode
      # "this device passed 2FA recently" — issuing one to a user who didn't
      # would create a path to silently re-auth them indefinitely after they
      # later enable 2FA. Users without 2FA still re-do the OAuth bounce on
      # session expiry (status quo); users with 2FA get the silent refresh.
      SecurityAuditLog.log_login_success(
        user: identity.user,
        ip: request.remote_ip,
        user_agent: request.user_agent,
      )
      redirect_to '/login/return'
    else
      # This scenario is unlikely but we must check in order to guarantee that tenant settings are properly enforced
      SecurityAuditLog.log_login_failure(
        email: request.env['omniauth.auth']&.info&.email || 'unknown',
        ip: request.remote_ip,
        reason: "oauth_provider_not_enabled",
        user_agent: request.user_agent,
      )
@sidebar_mode = 'none'
      provider = ERB::Util.html_escape(request.env['omniauth.auth'].provider)
      subdomain = ERB::Util.html_escape(original_tenant.subdomain)
      render status: 403, layout: 'application', html: "OAuth provider <code>#{provider}</code> is not enabled for subdomain <code>#{subdomain}</code>".html_safe
    end
  end

  # If the callback is to /auth/failure
  def oauth_failure
    failure_type = params[:message].to_s
    friendly_message = case failure_type
                       when "invalid_credentials"
                         "Invalid email or password. Please try again."
                       when "csrf_detected"
                         "Your login session expired. Please try again."
                       when "access_denied"
                         "Access was denied by the provider. Please try again."
                       else
                         "We couldn't complete your login. Please try again."
                       end
    SecurityAuditLog.log_login_failure(
      email: params[:email] || 'unknown',
      ip: request.remote_ip,
      reason: failure_type.presence || 'oauth_failure',
      user_agent: request.user_agent,
    )
    redirect_to '/login', alert: friendly_message
  end

  # Step 3: redirect back to original tenant subdomain with a token cookie
  def return
    # This is the final step on the auth subdomain after the user has authenticated with the OAuth provider.
    if current_user && request.subdomain == auth_subdomain
      # Expected scenario
      redirect_to_original_tenant
    else
      # Unexpected scenario. Start over.
      redirect_to '/login'
    end
  end

  # Step 4: process the token cookie and redirect to the resource path or root path
  def internal_callback
    # This is the callback to the original tenant from the auth domain, completing the authentication process.
    if cookies[:token] && request.subdomain != auth_subdomain
      # Expected scenario
      process_token_and_redirect_to_resource_or_root
    else
      # Unexpected scenario. Delete cookie and start over.
      delete_token_cookie if cookies[:token]
      redirect_to '/login'
    end
  end
  # </login>

  # <logout>
  def destroy
    SecurityAuditLog.log_logout(user: current_user, ip: request.remote_ip) if current_user
    revoke_current_refresh_token!(reason: "user_logout")
    revoke_current_push_subscription!
    logout_user!

    redirect_to '/logout-success'
  end

  def logout_success
    if current_user
      # user is still logged in
      redirect_to root_path
    end
  end
  # </logout>

  private

  def is_auth_controller?
    true
  end

  def redirect_to_auth_domain
    raise 'Unexpected error. Wrong subdomain.' if request.subdomain == auth_subdomain
    set_shared_domain_cookie(:redirect_to_subdomain, request.subdomain)
    if params[:redirect_to_resource] && params[:redirect_to_resource].length > 0
      resource = LinkParser.parse_path(params[:redirect_to_resource])
      set_shared_domain_cookie(:redirect_to_resource, resource.path) if resource && resource.tenant_id == current_tenant.id
    elsif params[:code]
      set_shared_domain_cookie(:collective_invite_code, params[:code])
    end
    redirect_to auth_domain_login_url,
                allow_other_host: true
  end

  def tenant_domain_callback_url(tenant)
    "https://#{tenant.subdomain}.#{ENV['HOSTNAME']}/login/callback"
  end

  def original_tenant
    return @original_tenant if defined?(@original_tenant)
    @original_tenant = Tenant.find_by(subdomain: cookies[:redirect_to_subdomain])
    @original_tenant ||= Tenant.find_by(subdomain: ENV['PRIMARY_SUBDOMAIN'])
  end

  def redirect_to_original_tenant
    raise 'Unexpected error. Wrong subdomain.' if request.subdomain != auth_subdomain
    # IMPORTANT: Call original_tenant BEFORE deleting the cookie, since original_tenant
    # reads from cookies[:redirect_to_subdomain]
    tenant = original_tenant
    delete_redirect_to_subdomain_cookie
    # No tenant-access check here by design: the token only proves "this user
    # authenticated"; whether they may access the tenant is enforced on the
    # tenant subdomain in process_token_and_redirect_to_resource_or_root
    # (membership / invite / require_invite? checks, suspension, and the
    # explicit-acceptance flow). Checking here would duplicate that gate
    # with a second, divergence-prone copy.
    return redirect_to root_path unless tenant && current_user
    token = encrypt_token(tenant.id, current_user.id)
    set_shared_domain_cookie(:token, token, path: "/login/callback")
    session.delete(:user_id) # auth subdomain should never retain a user session
    url = tenant_domain_callback_url(tenant)
    redirect_to url, allow_other_host: true
  end

  def process_token_and_redirect_to_resource_or_root
    # user is returning from auth domain after authenticating
    raise 'Unexpected error. Token required.' unless cookies[:token]
    raise 'Unexpected subdomain.' if cookies[:redirect_to_subdomain]
    raise 'Unexpected error. Subdomain mismatch.' if request.subdomain == auth_subdomain
    tenant_id, user_id = decrypt_token(cookies[:token])
    delete_token_cookie
    tenant = Tenant.find(tenant_id)
    if tenant && tenant.subdomain != request.subdomain
      # user is trying to access a different tenant than the one they authenticated with.
      # This should not happen, so we raise an error.
      raise 'Unexpected error. Tenant mismatch.'
    end
    @current_user = User.find(user_id)

    # Check if user is suspended
    if @current_user.suspended?
      SecurityAuditLog.log_suspended_login_attempt(user: @current_user, ip: request.remote_ip)
      @sidebar_mode = 'none'
      render status: 403, layout: 'application', template: 'sessions/403_suspended'
      return
    end

    tenant_user = tenant.tenant_users.find_by(user: @current_user)
    session[:user_id] = @current_user.id
    session[:logged_in_at] = Time.current.to_i
    session[:last_activity_at] = Time.current.to_i
    # Consume the invite cookie before any redirect branching, so a leftover
    # redirect_to_resource cookie can't starve the invite: whichever redirect
    # wins, the pending invite survives in the session for the signup flow.
    invite = consume_collective_invite_cookie!(member: tenant_user.present?)
    if tenant_user || invite || !tenant.require_invite?
      redirect_to_resource_or_invite_or_root(invite, member: tenant_user.present?)
    else
      # user is signed in but not a member of this tenant and there's no
      # invite cookie — send them to the friendly explainer rather than a 403
      redirect_to "/invite-required"
    end
  end

  # Resolves and deletes the shared-domain invite cookie set before the OAuth
  # round-trip. For non-members the invite is stashed per-tenant in the
  # session so the rest of the signup flow can recover it. Returns the invite
  # when it's still acceptable, nil otherwise.
  def consume_collective_invite_cookie!(member:)
    code = cookies[:collective_invite_code]
    return nil if code.blank?

    delete_collective_invite_cookie
    # Query needs to bypass collective scope because current_collective
    # will be different than the invite collective.
    invite = Invite.tenant_scoped_only(current_tenant.id).find_by(code: code)
    return nil unless invite && invite.is_acceptable_by_user?(@current_user)

    stash_pending_invite!(invite) unless member
    invite
  end

  def redirect_to_resource_or_invite_or_root(invite, member:)
    if cookies[:redirect_to_resource]
      redirect_to_resource_if_allowed
    elsif invite && member
      # Existing members accept additional-collective invites on the
      # collective's join page.
      redirect_to "#{invite.collective.path}/join?#{{ code: invite.code }.to_query}"
    elsif invite
      # Joining is explicit: the confirmation page performs the tenant +
      # collective join when the user accepts.
      redirect_to invite_required_path(code: invite.code)
    elsif (claim_path = consume_pending_agent_signup_claim_path!)
      # The user followed an agent signup claim link while logged out. A
      # non-member goes there too: the claim page knows what they still need.
      redirect_to claim_path
    else
      redirect_to root_path
    end
  end

  def redirect_to_resource_if_allowed
    resource_path = cookies[:redirect_to_resource]
    delete_redirect_to_resource_cookie
    resource = LinkParser.parse_path(resource_path)
    if resource && resource.tenant_id == current_tenant.id
      redirect_to resource.path
    else
      redirect_to root_path
    end
  end

  def encrypt_token(tenant_id, user_id)
    timestamp = Time.now.to_i
    token = encryptor.encrypt_and_sign("#{tenant_id}:#{user_id}:#{timestamp}")
  end

  def decrypt_token(token)
    tenant_id, user_id, timestamp = encryptor.decrypt_and_verify(token).split(':')
    # Redirects happen immediately after authentication,
    # so 30 seconds should be more than enough time for the token to be processed.
    raise 'Token expired' if Time.now.to_i - timestamp.to_i > 30.seconds
    [tenant_id, user_id]
  end

  def set_shared_domain_cookie(key, value, path: nil)
    cookie = {
      value: value,
      domain: ".#{ENV['HOSTNAME']}",
      httponly: true,
      secure: !Rails.env.test? && (Rails.env.production? || ENV["HOST_MODE"] == "caddy"),
      same_site: :lax,
    }
    cookie[:path] = path if path
    cookies[key] = cookie
  end

  def delete_token_cookie
    delete_shared_domain_cookie(:token, path: "/login/callback")
  end

  def delete_redirect_to_subdomain_cookie
    delete_shared_domain_cookie(:redirect_to_subdomain)
  end

  def delete_redirect_to_resource_cookie
    delete_shared_domain_cookie(:redirect_to_resource)
  end

  def delete_collective_invite_cookie
    delete_shared_domain_cookie(:collective_invite_code)
  end

  def set_auth_sidebar
    @sidebar_mode = 'none'
    @hide_header = true
  end

end