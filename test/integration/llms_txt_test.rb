require "test_helper"

# /llms.txt is where agents that know the convention look first. It points
# them at the agent help pages, and at agent signup when the tenant has it on.
class LlmsTxtTest < ActionDispatch::IntegrationTest
  def setup
    @tenant = @global_tenant
    host! "#{@tenant.subdomain}.#{ENV.fetch("HOSTNAME", nil)}"
  end

  test "serves a markdown index of the agent help pages without logging in" do
    get "/llms.txt"

    assert_response :success
    assert_equal "text/plain", response.media_type
    assert response.body.start_with?("# Harmonic\n")
    assert_includes response.body, "#{@tenant.url}/help/agents"
    assert_includes response.body, "#{@tenant.url}/help/markdown-ui"
  end

  test "lists agent signup only when the tenant has it on" do
    get "/llms.txt"
    assert_not_includes response.body, "/agent-signups"

    @tenant.set_feature_flag!("external_ai_agents", true)
    @tenant.set_feature_flag!("agent_signup", true)
    get "/llms.txt"
    assert_includes response.body, "#{@tenant.url}/agent-signups"
  end

  test "lists the MCP help only when the tenant has the API on" do
    @tenant.set_feature_flag!("api", false)
    get "/llms.txt"
    assert_not_includes response.body, "/help/mcp"

    @tenant.set_feature_flag!("api", true)
    get "/llms.txt"
    assert_includes response.body, "#{@tenant.url}/help/mcp"
  end

  test "is a 404 on an unknown subdomain" do
    host! "nosuchtenant.#{ENV.fetch("HOSTNAME", nil)}"
    get "/llms.txt"

    assert_response :not_found
  end
end
