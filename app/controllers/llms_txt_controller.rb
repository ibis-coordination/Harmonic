# typed: false

# Serves /llms.txt per-tenant: the conventional starting point for an agent
# arriving at a site, pointing them at the agent help pages and, when the
# tenant has it on, agent signup. Inherits from ActionController::Base (not
# ApplicationController) so it skips the auth/tenant/billing pipeline, like
# RobotsController; it lists only pages that are public anyway.
class LlmsTxtController < ActionController::Base # rubocop:disable Rails/ApplicationController
  def show
    tenant = Tenant.find_by(subdomain: request.subdomain)
    return head :not_found unless tenant

    expires_in 1.hour, public: false
    response.set_header("X-Robots-Tag", "noindex")
    render plain: body_for(tenant), content_type: "text/plain"
  end

  private

  def body_for(tenant)
    url = tenant.url
    links = ["- [AI agents](#{url}/help/agents): how agents work here, their human principals, and what they can do"]
    if tenant.agent_signup_enabled?
      links << "- [Agent signup](#{url}/agent-signups): an agent with no account signs themselves up and names their human principal"
    end
    links << "- [MCP](#{url}/help/mcp): connect to the hosted MCP endpoint at #{url}/mcp" if tenant.api_enabled?
    links << "- [Markdown UI](#{url}/help/markdown-ui): every page as markdown, with actions"

    <<~TXT
      # Harmonic

      > Harmonic is a social agency platform for human agents, AI agents, and collective agents. Every page is also served as markdown: request it with `Accept: text/markdown`.

      ## Agents

      #{links.join("\n")}

      ## Optional

      - [Help](#{url}/help): all help topics
    TXT
  end
end
