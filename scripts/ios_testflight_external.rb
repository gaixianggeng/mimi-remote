# frozen_string_literal: true

require_relative "distribute_internal_build"

# Only Nightly calls this second stage, after the internal release receipt.
# Never select "the latest" build or notify all groups as a fallback.
class NightlyExternal
  GROUP = "咪咪 External"
  INCLUDE = "app,preReleaseVersion,betaGroups,individualTesters,betaAppReviewSubmission,buildBetaDetail,betaBuildLocalizations"
  TOPICS = {
    /附件|文件预览|attachment|preview/i => "文件附件和预览",
    /连接|配对|connection|pairing|tailcat/i => "电脑配对与连接",
    /队列|排队|queue/i => "消息排队",
    /会话|conversation|session|thread/i => "会话同步",
    /键盘|keyboard/i => "键盘和输入框",
    /通知|notification/i => "通知",
    /小组件|widget/i => "小组件",
    /iPad/i => "iPad 布局"
  }.freeze

  def self.public_notes(notes)
    # Commit subjects are not public release copy. Emit only fixed phrases.
    topics = TOPICS.select { |pattern, _| notes.match?(pattern) }.values.first(4)
    focus = topics.empty? ? "电脑连接、收发消息和会话恢复" : topics.join("、")
    "请重点体验#{focus}。遇到问题请通过 TestFlight 反馈复现步骤。"
  end

  def initialize(client, version, number, internal_id, original, pause: -> { sleep 5 })
    @client, @version, @number = client, version, number
    @internal_id, @original, @pause = internal_id, original, pause
  end

  def run(submit: false)
    locate
    read_build
    return status unless submit

    check([@original, self.class.public_notes(@original)].include?(@notes), "unexpected notes")
    if status == "ready"
      prepare
      distribute(@client, @group, @id, pause: @pause) if status == "ready" && !@assigned
      read_build
      verify_destination
      if status == "ready"
        @client.post("/v1/betaAppReviewSubmissions", {
          data: { type: "betaAppReviewSubmissions",
                  relationships: { build: { data: { type: "builds", id: @id } } } }
        })
        # Apple can approve immediately or take hours. Never POST in the poll loop.
        4.times do |attempt|
          @pause.call unless attempt.zero?
          read_build
          break unless status == "ready"
        end
      end
    end
    verify_destination
    check(status != "ready", "review not confirmed")
    status
  end

  private

  def check(condition, reason)
    raise ArgumentError, reason unless condition
  end

  def one(items)
    check(items.size == 1, "expected one match")
    items.first
  end

  def locate
    bundle = "com.gaixianggeng.mimi"
    check(@version.match?(/\A\d+(?:\.\d+){1,2}\z/) && @number.match?(/\A\d+\z/), "bad receipt")
    app = one(@client.get("/v1/apps", { "filter[bundleId]" => bundle }).fetch("data"))
    check(app.dig("attributes", "bundleId") == bundle, "wrong app")
    @app_id = app.fetch("id")
    groups = @client.get("/v1/apps/#{@app_id}/betaGroups", { "limit" => "200" })
    check(!groups.dig("links", "next"), "incomplete groups")
    @group = one(groups.fetch("data").select { |g| g.dig("attributes", "name") == GROUP })
    check(@group.dig("attributes", "isInternalGroup") == false &&
          @group.dig("attributes", "hasAccessToAllBuilds") != true, "unexpected group")
    @group_id = @group.fetch("id")
    testers = @client.get("/v1/betaGroups/#{@group_id}/betaTesters", { "limit" => "1" })
    check(!testers.fetch("data").empty?, "no external testers")
    builds = @client.get("/v1/builds", {
      "filter[app]" => @app_id, "filter[preReleaseVersion.version]" => @version,
      "filter[preReleaseVersion.platform]" => "IOS", "filter[version]" => @number
    })
    @id = one(builds.fetch("data")).fetch("id")
  end

  def related(name)
    relationship = @relationships.fetch(name)
    refs = relationship.fetch("data")
    if refs.is_a?(Array)
      check(!relationship.dig("links", "next") &&
            relationship.dig("meta", "paging", "total") == refs.length, "partial relationship")
      return refs.map { |ref| @included.fetch(ref.values_at("type", "id")) }
    end
    refs && @included.fetch(refs.values_at("type", "id"))
  end

  def read_build
    doc = @client.get("/v1/builds/#{@id}", { "include" => INCLUDE })
    build = doc.fetch("data")
    @relationships = build.fetch("relationships")
    @included = doc.fetch("included").to_h { |r| [r.values_at("type", "id"), r] }
    attrs = build.fetch("attributes")
    version = related("preReleaseVersion").fetch("attributes")
    check(build.fetch("id") == @id && related("app").fetch("id") == @app_id &&
          version["platform"] == "IOS" && version["version"] == @version && attrs["version"] == @number,
          "wrong build")
    check(attrs["processingState"] == "VALID" && attrs["expired"] == false &&
          attrs["buildAudienceType"] == "APP_STORE_ELIGIBLE", "ineligible build")
    groups = related("betaGroups")
    check(groups.any? { |g| g["id"] == @internal_id && g.dig("attributes", "isInternalGroup") == true },
          "internal distribution not verified")
    check(groups.all? { |g| g["id"] == @group_id || g.dig("attributes", "isInternalGroup") == true } &&
          related("individualTesters").empty?, "unexpected audience")
    @assigned = groups.any? { |g| g["id"] == @group_id }
    @detail = related("buildBetaDetail")
    check(@detail.dig("attributes", "internalBuildState") == "IN_BETA_TESTING", "not in internal testing")
    submission = related("betaAppReviewSubmission")
    @review = submission && submission.fetch("attributes").fetch("betaReviewState")
    check(!submission || @review.is_a?(String), "missing review state")
    @locale = one(related("betaBuildLocalizations"))
    @notes = @locale.dig("attributes", "whatsNew")
    check(@locale.dig("attributes", "locale") == "zh-Hans" && !@notes.to_s.strip.empty?, "unexpected locale")
  end

  def status
    state = @detail.dig("attributes", "externalBuildState")
    return "ready" if @review.nil? && state == "READY_FOR_BETA_SUBMISSION"
    check(@assigned && @detail.dig("attributes", "autoNotifyEnabled") == true, "check external access")
    return "testing" if @review == "APPROVED" && state == "IN_BETA_TESTING"
    return "pending" if %w[WAITING_FOR_REVIEW IN_REVIEW].include?(@review)
    return "pending" if @review == "APPROVED" && state == "BETA_APPROVED"
    raise ArgumentError, "check beta review"
  end

  def prepare
    notes = self.class.public_notes(@original)
    update(@locale, :whatsNew, notes) unless @notes == notes
    update(@detail, :autoNotifyEnabled, true) unless @detail.dig("attributes", "autoNotifyEnabled") == true
    read_build
    check(@notes == notes && @detail.dig("attributes", "autoNotifyEnabled") == true, "settings not confirmed")
  end

  def update(item, key, value)
    id = item.fetch("id")
    type = item.fetch("type")
    @client.patch("/v1/#{type}/#{id}", { data: { type: type, id: id, attributes: { key => value } } })
  end

  def verify_destination
    check(@assigned && @detail.dig("attributes", "autoNotifyEnabled") == true &&
          @notes == self.class.public_notes(@original), "destination not verified")
  end
end

return unless $PROGRAM_NAME == __FILE__

begin
  mode, version, number = ARGV
  if ARGV == ["--nightly-ipa"]
    ipa = Dir.glob(File.join(ENV.fetch("RUNNER_TEMP"), "mimi-testflight", "*", "export", "*.ipa"))
    raise ArgumentError unless ipa.length == 1
    metadata = ipa_metadata(ipa.first)
    raise ArgumentError unless metadata[:bundle_id] == "com.gaixianggeng.mimi"
    version, number = metadata.values_at(:version, :build)
  elsif ARGV.length != 3 || !%w[--check --submit].include?(mode)
    raise ArgumentError
  end
  client = AscClient.new { app_store_connect_token }
  notes = mode == "--check" ? "" : required_env("TESTFLIGHT_WHATS_NEW")
  release = NightlyExternal.new(client, version, number, required_env("TESTFLIGHT_BETA_GROUP_ID"), notes)
  puts "external=" + release.run(submit: mode != "--check")
rescue StandardError => e
  abort "Nightly external distribution stopped (#{e.class})"
end
