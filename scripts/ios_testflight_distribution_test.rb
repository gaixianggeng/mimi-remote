# frozen_string_literal: true

require_relative "distribute_internal_build"
require "stringio"

# No gems, Apple credentials, or network required.
class FakeASC
  attr_reader :posts

  def initialize(pages, missing: 0)
    @pages = pages
    @posts = 0
    @missing = missing
  end

  def get(path, query)
    raise unless ["/v1/apps/app/betaGroups", "/v1/betaGroups/group/builds"].include?(path)
    raise unless query["limit"] == "200" || query["cursor"] == "next"
    @pages.shift || raise("unexpected read")
  end

  def post(path, body)
    raise unless path == "/v1/builds/build/relationships/betaGroups"
    raise unless body == { data: [{ type: "betaGroups", id: "group" }] }
    @posts += 1
    raise AscClient::AssociationNotReady if @posts <= @missing
  end
end

def rejected
  yield
  raise "expected failure"
rescue SystemExit => e
  raise if e.success?
end

empty = { "data" => [] }
found = { "data" => [{ "id" => "build" }] }
group = { "id" => "group", "attributes" => { "isInternalGroup" => true } }
pause = -> {}
original = $stderr
begin
  $stderr = StringIO.new
  raise unless internal_group(FakeASC.new([{ "data" => [group] }]), "app", "group") == group
  rejected { internal_group(FakeASC.new([empty]), "app", "group") }
  rejected { internal_group(FakeASC.new([{ "data" => [{ "id" => "group" }] }]), "app", "group") }
  page = empty.merge("links" => { "next" => "https://api.appstoreconnect.apple.com/v1/betaGroups/group/builds?cursor=next" })
  client = FakeASC.new([page, found])
  distribute(client, group, "build", pause: pause)
  raise unless client.posts.zero?
  rejected { find_resource(FakeASC.new([page]), "/v1/apps/app/betaGroups", "group") }
  client = FakeASC.new([empty, found])
  distribute(client, group, "build", pause: pause)
  raise unless client.posts == 1
  client = FakeASC.new([empty, empty, empty, found], missing: 1)
  distribute(client, group, "build", pause: pause)
  raise unless client.posts == 2
  client = FakeASC.new([empty, found], missing: 1)
  distribute(client, group, "build", pause: pause)
  raise unless client.posts == 1
  client = FakeASC.new([empty, found])
  auto = group.merge("attributes" => { "hasAccessToAllBuilds" => true })
  distribute(client, auto, "build", pause: pause)
  raise unless client.posts.zero?
  client = FakeASC.new([empty] * 11, missing: 10)
  rejected { distribute(client, group, "build", pause: pause) }
  raise unless client.posts == 10
  client = FakeASC.new([empty] * 11)
  rejected { distribute(client, group, "build", pause: pause) }
  raise unless client.posts == 1
ensure
  $stderr = original
end
puts "Internal distribution tests passed"

require_relative "ios_testflight_external_test"
