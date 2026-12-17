# frozen_string_literal: true

require_relative "ios_testflight_external"

# Keep the relationship shapes (including shared IDs across resource types)
# identical to App Store Connect, without any signing or network access.
class ExternalFixture
  attr_accessor :extra_group, :testers, :audience, :review, :notify, :note, :internal, :assigned,
                :platform, :expired, :individuals, :lost_response, :delayed, :detail_state
  attr_reader :writes

  def initialize
    @writes = []
    @testers = [{}]
    @notify = @assigned = @expired = false
    @audience = "APP_STORE_ELIGIBLE"
    @note = "fix: 会话 private-subject"
    @internal = true
    @platform = "IOS"
    @individuals = []
  end

  def release(submit: true)
    NightlyExternal.new(self, "1.0", "42", "internal", "fix: 会话 private-subject", pause: -> {}).run(submit: submit)
  end

  def resource(type, id, attributes = {})
    { "type" => type, "id" => id, "attributes" => attributes }
  end

  def get(path, query)
    group = resource("betaGroups", "target", "name" => NightlyExternal::GROUP, "isInternalGroup" => false)
    app = resource("apps", "app", "bundleId" => "com.gaixianggeng.mimi")
    case path
    when "/v1/apps"
      { "data" => [app] }
    when "/v1/apps/app/betaGroups"
      { "data" => [group, @extra_group].compact }
    when "/v1/betaGroups/target/betaTesters"
      { "data" => @testers }
    when "/v1/builds"
      raise unless query.values == %w[app 1.0 IOS 42]
      { "data" => [resource("builds", "b")] }
    when "/v1/betaGroups/target/builds"
      { "data" => @assigned ? [resource("builds", "b")] : [] }
    when "/v1/builds/b"
      raise unless query.fetch("include") == NightlyExternal::INCLUDE
      snapshot(app, group)
    else raise "unexpected GET"
    end
  end

  def snapshot(app, group)
    build = resource("builds", "b", "processingState" => "VALID", "expired" => @expired,
                     "version" => "42", "buildAudienceType" => @audience)
    groups = [resource("betaGroups", "internal", "isInternalGroup" => @internal)]
    groups << group if @assigned
    state = @detail_state || (@review == "APPROVED" ? "IN_BETA_TESTING" : "READY_FOR_BETA_SUBMISSION")
    members = {
      "app" => app,
      "preReleaseVersion" => resource("preReleaseVersions", "v", "version" => "1.0", "platform" => @platform),
      "betaGroups" => groups,
      "individualTesters" => @individuals,
      "betaAppReviewSubmission" => @review && resource("betaAppReviewSubmissions", "b", "betaReviewState" => @review),
      "buildBetaDetail" => resource("buildBetaDetails", "b", "internalBuildState" => "IN_BETA_TESTING",
                                    "externalBuildState" => state, "autoNotifyEnabled" => @notify),
      "betaBuildLocalizations" => [resource("betaBuildLocalizations", "loc", "locale" => "zh-Hans", "whatsNew" => @note)]
    }
    build["relationships"] = members.transform_values do |value|
      link = { "data" => value }
      link["meta"] = { "paging" => { "total" => value.size } } if value.is_a?(Array)
      link
    end
    { "data" => build, "included" => members.values.flatten.compact }
  end

  def patch(path, body)
    @writes << path
    case path
    when "/v1/betaBuildLocalizations/loc"
      @note = body.fetch(:data).fetch(:attributes).fetch(:whatsNew)
    when "/v1/buildBetaDetails/b"
      @notify = body.fetch(:data).fetch(:attributes).fetch(:autoNotifyEnabled)
    else raise "unexpected PATCH"
    end
  end

  def post(path, body)
    @writes << path
    raise unless @notify && !@note.include?("private-subject")
    case path
    when "/v1/builds/b/relationships/betaGroups"
      raise unless body == { data: [{ type: "betaGroups", id: "target" }] }
      @assigned = true
    when "/v1/betaAppReviewSubmissions"
      raise unless @assigned && !@review && body == {
        data: { type: "betaAppReviewSubmissions", relationships: { build: { data: { type: "builds", id: "b" } } } }
      }
      @review = "WAITING_FOR_REVIEW" unless @delayed
      raise IOError if @lost_response
    else raise "unexpected POST"
    end
  end
end

def expect_external_error(error = ArgumentError)
  yield
  raise "unexpected success"
rescue error
  true
end

client = ExternalFixture.new
raise unless client.release(submit: false) == "ready" && client.writes.empty?
raise unless client.release == "pending" && client.note.include?("会话同步") && client.writes.length == 4
client.review = "IN_REVIEW"
raise unless client.release == "pending"
client.review = "APPROVED"
raise unless client.release == "testing" && client.release(submit: false) == "testing"
client.review = "REJECTED"
expect_external_error { client.release }
raise unless client.writes.length == 4

client = ExternalFixture.new
client.lost_response = true
expect_external_error(IOError) { client.release }
raise unless client.release == "pending" && client.writes.length == 4

client = ExternalFixture.new
client.delayed = true
expect_external_error { client.release }
raise unless client.writes.count("/v1/betaAppReviewSubmissions") == 1

client = ExternalFixture.new
client.notify = client.assigned = true
raise unless client.release == "pending" && client.writes.length == 2

{
  internal: false, audience: "INTERNAL_ONLY", platform: "MAC_OS", testers: [], expired: true,
  note: "operator edited", detail_state: "EXPIRED", review: "REJECTED",
  individuals: [client.resource("betaTesters", "other")],
  extra_group: client.resource("betaGroups", "duplicate", "name" => NightlyExternal::GROUP)
}.each do |key, value|
  client = ExternalFixture.new
  client.public_send("#{key}=", value)
  expect_external_error { client.release }
  raise unless client.writes.empty?
end

puts "Nightly external distribution tests passed"

require "yaml"
workflow = YAML.safe_load(File.read(File.expand_path("../.github/workflows/ios-ci.yml", __dir__)))
steps = workflow.fetch("jobs").fetch("app-store-release").fetch("steps")
external = steps.select { |step| step["run"].to_s.include?("ios_testflight_external.rb") }
raise unless external.length == 1 && external.first["run"] == "ruby scripts/ios_testflight_external.rb --nightly-ipa"
raise unless external.first["if"] == "inputs.publish_internal_testflight && github.workflow_ref == " \
  "'gaixianggeng/mimi-remote/.github/workflows/nightly.yml@refs/heads/main'"
raise unless steps.index(external.first) > steps.index { |step| step["name"] == "Upload Nightly TestFlight evidence" }
