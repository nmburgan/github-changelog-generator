# frozen_string_literal: true

describe GitHubChangelogGenerator::GraphQLFetcher, :offline do
  def stub_graphql(repository)
    stub_request(:post, "https://api.github.com/graphql")
      .with { |request| yield JSON.parse(request.body) }
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(data: { repository: repository }))
  end

  let(:client) { GitHubChangelogGenerator::OctoFetcher.new(user: "owner", project: "repo", token: "token").client }
  let(:fetcher) { described_class.new(client, "owner", "repo") }
  let(:sha) { "a" * 40 }

  describe "#tag_dates" do
    def page(nodes, next_cursor = nil)
      { refs: { pageInfo: { hasNextPage: !next_cursor.nil?, endCursor: next_cursor }, nodes: nodes } }
    end

    it "returns when a lightweight tag's commit was committed, in UTC, by the sha of the commit" do
      stub_graphql(page([{ target: { oid: sha, committedDate: "2020-01-02T01:30:00+02:00" } }])) do |body|
        body["variables"] == { "owner" => "owner", "name" => "repo", "cursor" => nil } &&
          body["query"].include?('refs(refPrefix: "refs/tags/", first: 100, after: $cursor)')
      end

      dates = fetcher.tag_dates

      aggregate_failures do
        expect(dates).to eq(sha => Time.utc(2020, 1, 1, 23, 30, 0))
        expect(dates[sha]).to be_utc
      end
    end

    it "reads the commit behind an annotated tag" do
      stub_graphql(page([{ target: { target: { oid: sha, committedDate: "2020-01-01T23:30:00Z" } } }])) { true }

      expect(fetcher.tag_dates).to eq(sha => Time.utc(2020, 1, 1, 23, 30, 0))
    end

    it "leaves out a tag that points at another tag or at no commit" do
      stub_graphql(page([{ target: { target: {} } }, { target: {} }])) { true }

      expect(fetcher.tag_dates).to eq({})
    end

    it "returns no dates for a repository without tags" do
      stub_graphql(page([])) { true }

      expect(fetcher.tag_dates).to eq({})
    end

    it "follows the cursor to the next page" do
      other_sha = "b" * 40
      stub_graphql(page([{ target: { oid: sha, committedDate: "2020-01-01T00:00:00Z" } }], "CURSOR")) { |body| body["variables"]["cursor"].nil? }
      stub_graphql(page([{ target: { oid: other_sha, committedDate: "2020-01-02T00:00:00Z" } }])) { |body| body["variables"]["cursor"] == "CURSOR" }

      expect(fetcher.tag_dates).to eq(sha => Time.utc(2020, 1, 1), other_sha => Time.utc(2020, 1, 2))
    end
  end

  describe "#events" do
    def closed_by(closer)
      { closedEvents: { nodes: [{ closer: closer }] } }
    end

    it "returns the closed event of an issue with the commit that closed it" do
      stub_graphql(n1: closed_by(oid: sha)) { |body| body["query"].include?("n1: issueOrPullRequest(number: 1)") }

      expect(fetcher.events([{ "number" => 1 }])).to eq(1 => [{ "event" => "closed", "commit_id" => sha }])
    end

    it "returns a closed event without a commit when a pull request or a person closed the issue" do
      stub_graphql(n1: closed_by({}), n2: closed_by(nil)) { true }

      expect(fetcher.events([{ "number" => 1 }, { "number" => 2 }]))
        .to eq(1 => [{ "event" => "closed", "commit_id" => nil }], 2 => [{ "event" => "closed", "commit_id" => nil }])
    end

    it "returns the merged event of a pull request with its merge commit" do
      stub_graphql(n3: { mergedEvents: { nodes: [{ commit: { oid: sha } }] } }) { true }

      expect(fetcher.events([{ "number" => 3 }])).to eq(3 => [{ "event" => "merged", "commit_id" => sha }])
    end

    it "leaves out an item that has no closed event, no merged event or no merge commit" do
      without_events = { n1: { closedEvents: { nodes: [] } }, n2: { mergedEvents: { nodes: [] } }, n3: { mergedEvents: { nodes: [{ commit: nil }] } } }
      stub_graphql(without_events) { true }

      expect(fetcher.events([{ "number" => 1 }, { "number" => 2 }, { "number" => 3 }])).to eq({})
    end

    it "asks for 50 items in one request" do
      closed = closed_by(nil)
      first = stub_graphql((1..50).to_h { |number| ["n#{number}", closed] }) { |body| body["query"].include?("n50:") && !body["query"].include?("n51:") }
      second = stub_graphql("n51" => closed) { |body| body["query"].include?("n51:") && !body["query"].include?("n50:") }

      found = fetcher.events((1..51).map { |number| { "number" => number } })

      aggregate_failures do
        expect(found.keys).to eq((1..51).to_a)
        expect(first).to have_been_requested.once
        expect(second).to have_been_requested.once
      end
    end

    it "makes the requests at once, and returns each item's own answer in item order when a later request is answered first" do
      requested = []
      second_requested = Async::Notification.new
      stub_request(:post, "https://api.github.com/graphql").to_return do |request|
        numbers = JSON.parse(request.body)["query"].scan(/n(\d+): /).flatten.map(&:to_i)
        requested << numbers.first
        second_requested.signal if numbers.first == 51
        # The first request waits until the second is made, so the second is answered first. When the second never comes, the guard ends the wait
        Async::Task.current.with_timeout(1) { second_requested.wait until requested.include?(51) } if numbers.first == 1
        repository = numbers.to_h { |number| ["n#{number}", closed_by(oid: "c#{number}")] }
        { status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(data: { repository: repository }) }
      end

      # The generator asks for the events inside a reactor
      found = Sync { fetcher.events((1..51).map { |number| { "number" => number } }) }

      expect(found.to_a).to eq((1..51).map { |number| [number, [{ "event" => "closed", "commit_id" => "c#{number}" }]] })
    end

    it "refuses a number that is not an integer" do
      expect { fetcher.events([{ "number" => "1) { id } n2: issue(number: 2" }]) }.to raise_error(ArgumentError)
    end

    it "asks GitHub for nothing when there are no items" do
      expect(fetcher.events([])).to eq({})
    end

    it "returns for each recorded item the closed or merged event that the REST API listed" do
      # The file contains, for the closed issues and merged pull requests of
      # github-changelog-generator/changelog_test, the name and commit of every
      # event the REST API listed, and GitHub's answer to the events query.
      recorded = JSON.parse(File.read(File.join(__dir__, "..", "files", "changelog_test_events.json")))
      stub_request(:post, "https://api.github.com/graphql")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(recorded["graphql"]))
      from_rest = recorded["items"].to_h do |item|
        name = item["pull_request"] ? "merged" : "closed"
        [item["number"], [item["events"].reverse.find { |event| event["event"] == name }]]
      end

      expect(fetcher.events(recorded["items"])).to eq(from_rest)
    end
  end

  describe "#comments" do
    def comments_page(bodies, more: false)
      { comments: { pageInfo: { hasNextPage: more }, nodes: bodies.map { |body| { body: body } } } }
    end

    it "returns the comments of each pull request in the order GitHub lists them" do
      stub_graphql(n5: comments_page(%w[first second])) { |body| body["query"].include?("n5: pullRequest(number: 5)") }

      expect(fetcher.comments([{ "number" => 5 }])).to eq(5 => [{ "body" => "first" }, { "body" => "second" }])
    end

    it "returns an empty list for a pull request without comments" do
      stub_graphql(n5: comments_page([])) { true }

      expect(fetcher.comments([{ "number" => 5 }])).to eq(5 => [])
    end

    it "leaves out only the pull request that has more comments than one request returns" do
      stub_graphql(n5: comments_page(%w[first], more: true), n6: comments_page(%w[only])) { true }

      expect(fetcher.comments([{ "number" => 5 }, { "number" => 6 }])).to eq(6 => [{ "body" => "only" }])
    end
  end

  it "raises with GitHub's messages when a query is answered with errors" do
    errors = [{ message: "Something went wrong" }, { message: "Try again" }]
    stub_request(:post, "https://api.github.com/graphql")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(data: nil, errors: errors))

    expect { fetcher.tag_dates }.to raise_error(StandardError, "Something went wrong, Try again")
  end
end
