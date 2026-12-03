# frozen_string_literal: true

VALID_TOKEN = "0123456789abcdef"
INVALID_TOKEN = "0000000000000000"

describe GitHubChangelogGenerator::OctoFetcher do
  let(:options) do
    {
      user: "github-changelog-generator",
      project: "changelog_test"
    }
  end

  let(:fetcher) { GitHubChangelogGenerator::OctoFetcher.new(options) }

  describe "#check_github_response" do
    context "when returns successfully" do
      it "returns block value" do
        expect(fetcher.send(:check_github_response) { 1 + 1 }).to eq(2)
      end
    end

    context "when raises Octokit::Unauthorized" do
      it "aborts" do
        expect(fetcher).to receive(:sys_abort).with("Error: wrong GitHub token")
        fetcher.send(:check_github_response) { raise(Octokit::Unauthorized) }
      end
    end

    context "when raises Octokit::Forbidden" do
      it "sleeps and retries and then aborts" do
        expect(fetcher).to receive(:sys_abort).with("Exceeded retry limit")
        fetcher.send(:check_github_response) { raise(Octokit::Forbidden) }
      end
    end
  end

  describe "#fetch_github_token" do
    token = GitHubChangelogGenerator::OctoFetcher::CHANGELOG_GITHUB_TOKEN
    context "when token in ENV exist" do
      before { stub_const("ENV", ENV.to_hash.merge(token => VALID_TOKEN)) }
      subject { fetcher.send(:fetch_github_token) }
      it { is_expected.to eq(VALID_TOKEN) }
    end

    context "when token in ENV is nil" do
      before { stub_const("ENV", ENV.to_hash.merge(token => nil)) }
      subject { fetcher.send(:fetch_github_token) }
      it { is_expected.to be_nil }
    end

    context "when token in options and ENV is nil" do
      let(:options) { { token: VALID_TOKEN } }

      before do
        stub_const("ENV", ENV.to_hash.merge(token => nil))
      end

      subject { fetcher.send(:fetch_github_token) }
      it { is_expected.to eq(VALID_TOKEN) }
    end

    context "when token in options and ENV specified" do
      let(:options) { { token: VALID_TOKEN } }

      before do
        stub_const("ENV", ENV.to_hash.merge(token => "no_matter_what"))
      end

      subject { fetcher.send(:fetch_github_token) }
      it { is_expected.to eq(VALID_TOKEN) }
    end
  end

  describe "#client" do
    it "sends requests that follow one another over the same connection" do
      server = TCPServer.new("127.0.0.1", 0)
      connections = 0
      server_thread = Thread.new do
        loop do
          socket = server.accept
          connections += 1
          while (line = socket.gets)
            socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}") if line == "\r\n"
          end
        end
      end
      local_fetcher = GitHubChangelogGenerator::OctoFetcher.new(user: "owner", project: "repo", github_endpoint: "http://127.0.0.1:#{server.addr[1]}/")
      WebMock.disable!

      3.times { local_fetcher.client.get("repos/owner/repo") }

      expect(connections).to eq(1)
    ensure
      WebMock.enable!
      server_thread.kill
      server.close
    end

    it "lets no more requests reach the connection pool at once than it has connections, and has the others wait", :offline do
      stub_request(:get, "https://api.github.com/repos/owner/repo")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(name: "repo"))
      in_flight = 0
      most_in_flight = 0
      all_started = false
      start = Async::Condition.new
      allow_any_instance_of(Faraday::Adapter::NetHttpPersistent).to receive(:call).and_wrap_original do |adapter_call, env|
        in_flight += 1
        most_in_flight = [most_in_flight, in_flight].max
        start.wait until all_started
        adapter_call.call(env)
      ensure
        in_flight -= 1
      end
      requests = GitHubChangelogGenerator::OctoFetcher::MAXIMUM_CONNECTIONS + 1

      names = Sync do
        tasks = Array.new(requests) { Async { fetcher.client.get("repos/owner/repo")[:name] } }
        all_started = true
        start.signal
        tasks.map(&:wait)
      end

      aggregate_failures do
        expect(names).to eq(Array.new(requests, "repo"))
        expect(most_in_flight).to eq(GitHubChangelogGenerator::OctoFetcher::MAXIMUM_CONNECTIONS)
      end
    end
  end

  describe "#fetch_all_tags" do
    context "when github_fetch_tags returns tags" do
      it "returns tags" do
        mock_tags = ["tag"]
        allow(fetcher).to receive(:github_fetch_tags).and_return(mock_tags)
        expect(fetcher.fetch_all_tags).to eq(mock_tags)
      end
    end
  end

  describe "#fetch_tag_shas" do
    let(:commits) do
      [
        { sha: "0", parents: [{ sha: "1" }, { sha: "6" }] },
        { sha: "1", parents: [{ sha: "2" }] },
        { sha: "2", parents: [{ sha: "3" }] },
        { sha: "3", parents: [{ sha: "4" }] },
        { sha: "4", parents: [{ sha: "5" }] },
        { sha: "5", parents: [] },
        { sha: "6", parents: [{ sha: "7" }, { sha: "8" }] },
        { sha: "7", parents: [{ sha: "9" }, { sha: "10" }] },
        { sha: "8", parents: [{ sha: "11" }, { sha: "12" }] },
        { sha: "9", parents: [] },
        { sha: "10", parents: [] },
        { sha: "11", parents: [] },
        { sha: "12", parents: [] }
      ]
    end

    let(:tag0) { { "name" => "tag-0", "commit" => { "sha" => "0" } } }
    let(:tag1) { { "name" => "tag-1", "commit" => { "sha" => "1" } } }
    let(:tag6) { { "name" => "tag-6", "commit" => { "sha" => "6" } } }

    before do
      allow(fetcher).to receive(:commits).and_return(commits)
    end

    it "should find all shas with single parents" do
      fetcher.fetch_tag_shas([tag1])
      expect(tag1["shas_in_tag"]).to eq(Set.new(%w[1 2 3 4 5]))
    end

    it "should find all shas with multiple parents" do
      fetcher.fetch_tag_shas([tag6])
      expect(tag6["shas_in_tag"]).to eq(Set.new(%w[6 7 8 9 10 11 12]))
    end

    it "should find all shas with mixed parents" do
      fetcher.fetch_tag_shas([tag0])
      expect(tag0["shas_in_tag"]).to eq(Set.new(%w[0 1 2 3 4 5 6 7 8 9 10 11 12]))
    end
  end

  describe "#github_fetch_tags" do
    context "when wrong token provided", :vcr do
      let(:options) do
        {
          user: "github-changelog-generator",
          project: "changelog_test",
          token: INVALID_TOKEN
        }
      end

      it "should raise Unauthorized error" do
        expect { fetcher.github_fetch_tags }.to raise_error SystemExit, "Error: wrong GitHub token"
      end
    end

    context "when API call is valid", :vcr do
      it "should return tags" do
        expected_tags = [{ "name" => "v0.0.3",
                           "zipball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/zipball/v0.0.3",
                           "tarball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/tarball/v0.0.3",
                           "commit" =>
                             { "sha" => "a0cba2b1a1ea9011ab07ee1ac140ba5a5eb8bd90",
                               "url" =>
                                 "https://api.github.com/repos/skywinder/changelog_test/commits/a0cba2b1a1ea9011ab07ee1ac140ba5a5eb8bd90" } },
                         { "name" => "v0.0.2",
                           "zipball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/zipball/v0.0.2",
                           "tarball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/tarball/v0.0.2",
                           "commit" =>
                             { "sha" => "9b35bb13dcd15b68e7bcbf10cde5eb937a54f710",
                               "url" =>
                                 "https://api.github.com/repos/skywinder/changelog_test/commits/9b35bb13dcd15b68e7bcbf10cde5eb937a54f710" } },
                         { "name" => "v0.0.1",
                           "zipball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/zipball/v0.0.1",
                           "tarball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/tarball/v0.0.1",
                           "commit" =>
                             { "sha" => "4c2d6d1ed58bdb24b870dcb5d9f2ceed0283d69d",
                               "url" =>
                                 "https://api.github.com/repos/skywinder/changelog_test/commits/4c2d6d1ed58bdb24b870dcb5d9f2ceed0283d69d" } },
                         { "name" => "0.0.4",
                           "zipball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/zipball/0.0.4",
                           "tarball_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/tarball/0.0.4",
                           "commit" =>
                             { "sha" => "ece0c3ab7142b21064b885061c55ede00ef6ce94",
                               "url" =>
                                 "https://api.github.com/repos/skywinder/changelog_test/commits/ece0c3ab7142b21064b885061c55ede00ef6ce94" } }]

        expect(fetcher.github_fetch_tags).to eq(expected_tags)
      end

      it "should return tags count" do
        tags = fetcher.github_fetch_tags
        expect(tags.size).to eq(4)
      end
    end

    context "when GitHub lists no tags", :offline do
      let(:options) { { user: "owner", project: "repo" } }

      it "returns no tags and warns" do
        stub_request(:get, "https://api.github.com/repos/owner/repo/tags?per_page=100")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: "[]")
        allow(GitHubChangelogGenerator::Helper.log).to receive(:warn)

        aggregate_failures do
          expect(fetcher.github_fetch_tags).to eq([])
          expect(GitHubChangelogGenerator::Helper.log).to have_received(:warn).with(/Can't find any tags/)
        end
      end
    end
  end

  describe "#fetch_closed_issues_and_pr" do
    context "when API call is valid", :vcr do
      it "returns issues" do
        issues, pull_requests = fetcher.fetch_closed_issues_and_pr
        expect(issues.size).to eq(7)
        expect(pull_requests.size).to eq(14)
      end

      it "returns issue with proper key/values" do
        issues, _pull_requests = fetcher.fetch_closed_issues_and_pr

        expected_issue = { "url" => "https://api.github.com/repos/skywinder/changelog_test/issues/14",
                           "repository_url" => "https://api.github.com/repos/skywinder/changelog_test",
                           "labels_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/issues/14/labels{/name}",
                           "comments_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/issues/14/comments",
                           "events_url" =>
                             "https://api.github.com/repos/skywinder/changelog_test/issues/14/events",
                           "html_url" => "https://github.com/skywinder/changelog_test/issues/14",
                           "id" => 95_419_412,
                           "number" => 14,
                           "title" => "Issue closed from commit from PR",
                           "user" =>
                             { "login" => "skywinder",
                               "id" => 3_356_474,
                               "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                               "gravatar_id" => "",
                               "url" => "https://api.github.com/users/skywinder",
                               "html_url" => "https://github.com/skywinder",
                               "followers_url" => "https://api.github.com/users/skywinder/followers",
                               "following_url" =>
                                 "https://api.github.com/users/skywinder/following{/other_user}",
                               "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                               "starred_url" =>
                                 "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                               "subscriptions_url" => "https://api.github.com/users/skywinder/subscriptions",
                               "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                               "repos_url" => "https://api.github.com/users/skywinder/repos",
                               "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                               "received_events_url" =>
                                 "https://api.github.com/users/skywinder/received_events",
                               "type" => "User",
                               "site_admin" => false },
                           "labels" => [],
                           "state" => "closed",
                           "locked" => false,
                           "assignee" => nil,
                           "assignees" => [],
                           "milestone" => nil,
                           "comments" => 0,
                           "created_at" => "2015-07-16T12:06:08Z",
                           "updated_at" => "2015-07-16T12:21:42Z",
                           "closed_at" => "2015-07-16T12:21:42Z",
                           "body" => "" }

        # Convert times to Time
        expected_issue.each_pair do |k, v|
          expected_issue[k] = Time.parse(v) if v.to_s.start_with?("2015-")
        end

        expect(issues.first).to eq(expected_issue)
      end

      it "returns pull request with proper key/values" do
        _issues, pull_requests = fetcher.fetch_closed_issues_and_pr

        expected_pr = { "url" => "https://api.github.com/repos/skywinder/changelog_test/issues/21",
                        "repository_url" => "https://api.github.com/repos/skywinder/changelog_test",
                        "labels_url" =>
                          "https://api.github.com/repos/skywinder/changelog_test/issues/21/labels{/name}",
                        "comments_url" =>
                          "https://api.github.com/repos/skywinder/changelog_test/issues/21/comments",
                        "events_url" =>
                          "https://api.github.com/repos/skywinder/changelog_test/issues/21/events",
                        "html_url" => "https://github.com/skywinder/changelog_test/pull/21",
                        "id" => 124_925_759,
                        "number" => 21,
                        "title" => "Merged br (should appear in change log with  #20)",
                        "user" =>
                          { "login" => "skywinder",
                            "id" => 3_356_474,
                            "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                            "gravatar_id" => "",
                            "url" => "https://api.github.com/users/skywinder",
                            "html_url" => "https://github.com/skywinder",
                            "followers_url" => "https://api.github.com/users/skywinder/followers",
                            "following_url" =>
                              "https://api.github.com/users/skywinder/following{/other_user}",
                            "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                            "starred_url" =>
                              "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                            "subscriptions_url" => "https://api.github.com/users/skywinder/subscriptions",
                            "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                            "repos_url" => "https://api.github.com/users/skywinder/repos",
                            "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                            "received_events_url" =>
                              "https://api.github.com/users/skywinder/received_events",
                            "type" => "User",
                            "site_admin" => false },
                        "labels" => [],
                        "state" => "closed",
                        "locked" => false,
                        "assignee" => nil,
                        "assignees" => [],
                        "milestone" => nil,
                        "comments" => 0,
                        "created_at" => "2016-01-05T09:24:08Z",
                        "updated_at" => "2016-01-05T09:26:53Z",
                        "closed_at" => "2016-01-05T09:24:27Z",
                        "pull_request" =>
                          { "url" => "https://api.github.com/repos/skywinder/changelog_test/pulls/21",
                            "html_url" => "https://github.com/skywinder/changelog_test/pull/21",
                            "diff_url" => "https://github.com/skywinder/changelog_test/pull/21.diff",
                            "patch_url" => "https://github.com/skywinder/changelog_test/pull/21.patch" },
                        "body" =>
                          "to test https://github.com/skywinder/github-changelog-generator/pull/305\r\nshould appear in change log with #20" }

        # Convert times to Time
        expected_pr.each_pair do |k, v|
          expected_pr[k] = Time.parse(v) if v.to_s.start_with?("2016-01")
        end

        expect(pull_requests.first).to eq(expected_pr)
      end

      it "returns issues with labels" do
        issues, _pull_requests = fetcher.fetch_closed_issues_and_pr
        expected = [[], [], ["Bug"], [], ["enhancement"], ["some label"], []]
        expect(issues.map { |i| i["labels"].map { |l| l["name"] } }).to eq(expected)
      end

      it "returns pull_requests with labels" do
        _issues, pull_requests = fetcher.fetch_closed_issues_and_pr
        expected = [[], [], [], [], [], ["enhancement"], [], [], ["invalid"], [], [], [], [], ["invalid"]]
        expect(pull_requests.map { |i| i["labels"].map { |l| l["name"] } }).to eq(expected)
      end
    end
  end

  describe "#fetch_closed_pull_requests" do
    context "when API call is valid", :vcr do
      it "returns pull requests" do
        pull_requests = fetcher.fetch_closed_pull_requests
        expect(pull_requests.size).to eq(14)
      end

      it "returns correct pull request keys" do
        pull_requests = fetcher.fetch_closed_pull_requests

        pr = pull_requests.first
        expect(pr.keys).to eq(%w[url id html_url diff_url patch_url issue_url number state locked title user body created_at updated_at closed_at merged_at merge_commit_sha assignee assignees milestone commits_url review_comments_url review_comment_url comments_url statuses_url head base _links])
      end
    end
  end

  context "when GitHub splits a list into pages", :offline do
    let(:options) { { user: "owner", project: "repo" } }
    let(:json) { { "Content-Type" => "application/json" } }

    # Answers every request for the list with 1 item that carries the number of the page, and links to the next
    # and the last page. Yields the number of the page before it answers
    def stub_pages(path, last_page)
      url = "https://api.github.com/repos/owner/repo/#{path}"
      stub_request(:get, /\A#{Regexp.escape(url)}\?/).to_return do |request|
        page = Integer(request.uri.query_values.fetch("page", "1"))
        yield page
        headers = page < last_page ? json.merge("Link" => %(<#{url}?page=#{page + 1}>; rel="next", <#{url}?page=#{last_page}>; rel="last")) : json
        { status: 200, headers: headers, body: JSON.generate([{ number: page }]) }
      end
    end

    shared_examples_for "a list whose pages after the first are asked for at once" do |path|
      it "asks for the pages after the first at once, and returns the items in page order when a later page is answered first" do
        requested = []
        page_3_requested = Async::Notification.new
        stub_pages(path, 3) do |page|
          requested << page
          page_3_requested.signal if page == 3
          # Page 2 waits until page 3 is asked for, so page 3 is answered first. When page 3 never comes, the guard ends the wait
          Async::Task.current.with_timeout(1) { page_3_requested.wait until requested.include?(3) } if page == 2
        end

        # The generator asks for the lists inside a reactor
        expect(Sync { items }).to eq([{ "number" => 1 }, { "number" => 2 }, { "number" => 3 }])
      end
    end

    describe "#github_fetch_tags" do
      it_behaves_like "a list whose pages after the first are asked for at once", "tags" do
        let(:items) { fetcher.github_fetch_tags }
      end

      it "raises the error of a page after the first that fails" do
        url = "https://api.github.com/repos/owner/repo/tags?per_page=100"
        stub_request(:get, url)
          .to_return(status: 200, headers: json.merge("Link" => %(<#{url}&page=2>; rel="next", <#{url}&page=2>; rel="last")), body: "[]")
        stub_request(:get, "#{url}&page=2").to_return(status: 502, headers: json, body: "{}")

        expect { fetcher.github_fetch_tags }.to raise_error(Octokit::BadGateway)
      end

      it "follows the next links when the first page names no last page" do
        url = "https://api.github.com/repos/owner/repo/tags?per_page=100"
        stub_request(:get, url)
          .to_return(status: 200, headers: json.merge("Link" => %(<#{url}&page=2>; rel="next")), body: JSON.generate([{ number: 1 }]))
        stub_request(:get, "#{url}&page=2").to_return(status: 200, headers: json, body: JSON.generate([{ number: 2 }]))

        expect(fetcher.github_fetch_tags).to eq([{ "number" => 1 }, { "number" => 2 }])
      end

      it "aborts with the message for a wrong token when a page after the first answers 401" do
        url = "https://api.github.com/repos/owner/repo/tags?per_page=100"
        stub_request(:get, url)
          .to_return(status: 200, headers: json.merge("Link" => %(<#{url}&page=2>; rel="next", <#{url}&page=2>; rel="last")), body: "[]")
        stub_request(:get, "#{url}&page=2").to_return(status: 401, headers: json, body: JSON.generate(message: "Bad credentials"))
        allow(GitHubChangelogGenerator::Helper.log).to receive(:error)

        expect { Sync { fetcher.github_fetch_tags } }.to raise_error(SystemExit, "Error: wrong GitHub token")
      end
    end

    describe "#fetch_closed_issues_and_pr" do
      it_behaves_like "a list whose pages after the first are asked for at once", "issues" do
        let(:items) { fetcher.fetch_closed_issues_and_pr.first }
      end

      context "with a maximum number of issues" do
        let(:options) { { user: "owner", project: "repo", max_issues: 2 } }

        it "asks for one page after the other, and stops after the page that reaches the maximum" do
          requested = []
          stub_pages("issues", 3) { |page| requested << page }

          issues, _pull_requests = fetcher.fetch_closed_issues_and_pr

          aggregate_failures do
            expect(issues).to eq([{ "number" => 1 }, { "number" => 2 }])
            expect(requested).to eq([1, 1, 2])
          end
        end
      end
    end

    describe "#fetch_closed_pull_requests" do
      it_behaves_like "a list whose pages after the first are asked for at once", "pulls" do
        let(:items) { fetcher.fetch_closed_pull_requests }
      end
    end
  end

  describe "#fetch_events_async" do
    context "when API call is valid", :vcr do
      it "populates issues" do
        issues = [{ "url" => "https://api.github.com/repos/skywinder/changelog_test/issues/14",
                    "repository_url" => "https://api.github.com/repos/skywinder/changelog_test",
                    "labels_url" =>
                      "https://api.github.com/repos/skywinder/changelog_test/issues/14/labels{/name}",
                    "comments_url" =>
                      "https://api.github.com/repos/skywinder/changelog_test/issues/14/comments",
                    "events_url" =>
                      "https://api.github.com/repos/skywinder/changelog_test/issues/14/events",
                    "html_url" => "https://github.com/skywinder/changelog_test/issues/14",
                    "id" => 95_419_412,
                    "number" => 14,
                    "title" => "Issue closed from commit from PR",
                    "user" =>
                      { "login" => "skywinder",
                        "id" => 3_356_474,
                        "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                        "gravatar_id" => "",
                        "url" => "https://api.github.com/users/skywinder",
                        "html_url" => "https://github.com/skywinder",
                        "followers_url" => "https://api.github.com/users/skywinder/followers",
                        "following_url" =>
                          "https://api.github.com/users/skywinder/following{/other_user}",
                        "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                        "starred_url" =>
                          "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                        "subscriptions_url" =>
                          "https://api.github.com/users/skywinder/subscriptions",
                        "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                        "repos_url" => "https://api.github.com/users/skywinder/repos",
                        "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                        "received_events_url" =>
                          "https://api.github.com/users/skywinder/received_events",
                        "type" => "User",
                        "site_admin" => false },
                    "labels" => [],
                    "state" => "closed",
                    "locked" => false,
                    "assignee" => nil,
                    "assignees" => [],
                    "milestone" => nil,
                    "comments" => 0,
                    "created_at" => "2015-07-16T12:06:08Z",
                    "updated_at" => "2015-07-16T12:21:42Z",
                    "closed_at" => "2015-07-16T12:21:42Z",
                    "body" => "" }]

        # Check that they are blank to begin with
        expect(issues.first["events"]).to be_nil

        fetcher.fetch_events_async(issues)
        issue_events = issues.first["events"]

        expected_events = [{ "id" => 357_462_189,
                             "url" =>
                               "https://api.github.com/repos/skywinder/changelog_test/issues/events/357462189",
                             "actor" =>
                               { "login" => "skywinder",
                                 "id" => 3_356_474,
                                 "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                                 "gravatar_id" => "",
                                 "url" => "https://api.github.com/users/skywinder",
                                 "html_url" => "https://github.com/skywinder",
                                 "followers_url" => "https://api.github.com/users/skywinder/followers",
                                 "following_url" =>
                                   "https://api.github.com/users/skywinder/following{/other_user}",
                                 "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                                 "starred_url" =>
                                   "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                                 "subscriptions_url" =>
                                   "https://api.github.com/users/skywinder/subscriptions",
                                 "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                                 "repos_url" => "https://api.github.com/users/skywinder/repos",
                                 "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                                 "received_events_url" =>
                                   "https://api.github.com/users/skywinder/received_events",
                                 "type" => "User",
                                 "site_admin" => false },
                             "event" => "referenced",
                             "commit_id" => "decfe840d1a1b86e0c28700de5362d3365a29555",
                             "commit_url" =>
                               "https://api.github.com/repos/skywinder/changelog_test/commits/decfe840d1a1b86e0c28700de5362d3365a29555",
                             "created_at" => "2015-07-16T12:21:16Z" },
                           { "id" => 357_462_542,
                             "url" =>
                               "https://api.github.com/repos/skywinder/changelog_test/issues/events/357462542",
                             "actor" =>
                               { "login" => "skywinder",
                                 "id" => 3_356_474,
                                 "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                                 "gravatar_id" => "",
                                 "url" => "https://api.github.com/users/skywinder",
                                 "html_url" => "https://github.com/skywinder",
                                 "followers_url" => "https://api.github.com/users/skywinder/followers",
                                 "following_url" =>
                                   "https://api.github.com/users/skywinder/following{/other_user}",
                                 "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                                 "starred_url" =>
                                   "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                                 "subscriptions_url" =>
                                   "https://api.github.com/users/skywinder/subscriptions",
                                 "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                                 "repos_url" => "https://api.github.com/users/skywinder/repos",
                                 "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                                 "received_events_url" =>
                                   "https://api.github.com/users/skywinder/received_events",
                                 "type" => "User",
                                 "site_admin" => false },
                             "event" => "closed",
                             "commit_id" => "decfe840d1a1b86e0c28700de5362d3365a29555",
                             "commit_url" =>
                               "https://api.github.com/repos/skywinder/changelog_test/commits/decfe840d1a1b86e0c28700de5362d3365a29555",
                             "created_at" => "2015-07-16T12:21:42Z" }]

        # Convert times to Time
        expected_events.map! do |event|
          event.each_pair do |k, v|
            event[k] = Time.parse(v) if v.to_s =~ /^201[56]-/
          end
        end

        expect(issue_events).to eq(expected_events)
      end
    end
  end

  describe "#fetch_date_of_tag" do
    context "when API call is valid", :vcr do
      it "returns date" do
        tag = { "name" => "v0.0.3",
                "zipball_url" =>
                  "https://api.github.com/repos/skywinder/changelog_test/zipball/v0.0.3",
                "tarball_url" =>
                  "https://api.github.com/repos/skywinder/changelog_test/tarball/v0.0.3",
                "commit" =>
                  { "sha" => "a0cba2b1a1ea9011ab07ee1ac140ba5a5eb8bd90",
                    "url" =>
                      "https://api.github.com/repos/skywinder/changelog_test/commits/a0cba2b1a1ea9011ab07ee1ac140ba5a5eb8bd90" } }

        skywinder = GitHubChangelogGenerator::OctoFetcher.new(
          user: "skywinder",
          project: "changelog_test"
        )
        dt = skywinder.fetch_date_of_tag(tag)
        expect(dt).to eq(Time.parse("2015-03-04 19:01:48 UTC"))
      end
    end

    context "when GitHub lists no commit", :offline do
      let(:options) { { user: "owner", project: "repo", release_branch: "main", since_commit: "2020-01-01 00:00:00" } }

      it "asks for the commit list, again when the commit lookup finds it empty, and then for the commit of the tag" do
        json = { "Content-Type" => "application/json" }
        list = stub_request(:get, %r{\Ahttps://api\.github\.com/repos/owner/repo/commits\?})
               .to_return(status: 200, headers: json, body: "[]")
        stub_request(:get, "https://api.github.com/repos/owner/repo/commits/abc")
          .to_return(status: 200, headers: json, body: JSON.generate(sha: "abc", commit: { committer: { date: "2020-01-02T00:00:00Z" } }))

        date = fetcher.fetch_date_of_tag("name" => "v1", "commit" => { "sha" => "abc" })

        aggregate_failures do
          expect(date).to eq(Time.utc(2020, 1, 2))
          expect(list).to have_been_requested.twice
        end
      end
    end
  end

  describe "#querystring_as_hash" do
    it "works on the blank URL" do
      expect { fetcher.send(:querystring_as_hash, "") }.not_to raise_error
    end

    it "where there are no querystring params" do
      expect { fetcher.send(:querystring_as_hash, "http://example.com") }.not_to raise_error
    end

    it "returns a String-keyed Hash of querystring params" do
      expect(fetcher.send(:querystring_as_hash, "http://example.com/o.html?str=18&wis=12")).to include("wis" => "12", "str" => "18")
    end
  end

  describe "#fetch_commit" do
    context "when API call is valid", :vcr do
      it "returns commit" do
        event = { "id" => 357_462_189,
                  "url" =>
                    "https://api.github.com/repos/skywinder/changelog_test/issues/events/357462189",
                  "actor" =>
                    { "login" => "github-changelog-generator",
                      "id" => 3_356_474,
                      "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=3",
                      "gravatar_id" => "",
                      "url" => "https://api.github.com/users/skywinder",
                      "html_url" => "https://github.com/skywinder",
                      "followers_url" => "https://api.github.com/users/skywinder/followers",
                      "following_url" =>
                        "https://api.github.com/users/skywinder/following{/other_user}",
                      "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}",
                      "starred_url" =>
                        "https://api.github.com/users/skywinder/starred{/owner}{/repo}",
                      "subscriptions_url" => "https://api.github.com/users/skywinder/subscriptions",
                      "organizations_url" => "https://api.github.com/users/skywinder/orgs",
                      "repos_url" => "https://api.github.com/users/skywinder/repos",
                      "events_url" => "https://api.github.com/users/skywinder/events{/privacy}",
                      "received_events_url" =>
                        "https://api.github.com/users/skywinder/received_events",
                      "type" => "User",
                      "site_admin" => false },
                  "event" => "referenced",
                  "commit_id" => "decfe840d1a1b86e0c28700de5362d3365a29555",
                  "commit_url" =>
                    "https://api.github.com/repos/skywinder/changelog_test/commits/decfe840d1a1b86e0c28700de5362d3365a29555",
                  "created_at" => "2015-07-16T12:21:16Z" }
        commit = fetcher.fetch_commit(event["commit_id"])

        expectations = [
          %w[sha decfe840d1a1b86e0c28700de5362d3365a29555],
          ["url",
           "https://api.github.com/repos/github-changelog-generator/changelog_test/commits/decfe840d1a1b86e0c28700de5362d3365a29555"],
          # OLD API: "https://api.github.com/repos/skywinder/changelog_test/git/commits/decfe840d1a1b86e0c28700de5362d3365a29555"],
          ["html_url",
           "https://github.com/github-changelog-generator/changelog_test/commit/decfe840d1a1b86e0c28700de5362d3365a29555"],
          ["author",
           { "login" => "skywinder", "node_id" => "MDQ6VXNlcjMzNTY0NzQ=", "id" => 3_356_474, "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=4", "gravatar_id" => "", "url" => "https://api.github.com/users/skywinder", "html_url" => "https://github.com/skywinder", "followers_url" => "https://api.github.com/users/skywinder/followers", "following_url" => "https://api.github.com/users/skywinder/following{/other_user}", "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}", "starred_url" => "https://api.github.com/users/skywinder/starred{/owner}{/repo}", "subscriptions_url" => "https://api.github.com/users/skywinder/subscriptions", "organizations_url" => "https://api.github.com/users/skywinder/orgs", "repos_url" => "https://api.github.com/users/skywinder/repos", "events_url" => "https://api.github.com/users/skywinder/events{/privacy}", "received_events_url" => "https://api.github.com/users/skywinder/received_events", "type" => "User", "site_admin" => false }],
          ["committer",
           { "login" => "skywinder", "node_id" => "MDQ6VXNlcjMzNTY0NzQ=", "id" => 3_356_474, "avatar_url" => "https://avatars.githubusercontent.com/u/3356474?v=4", "gravatar_id" => "", "url" => "https://api.github.com/users/skywinder", "html_url" => "https://github.com/skywinder", "followers_url" => "https://api.github.com/users/skywinder/followers", "following_url" => "https://api.github.com/users/skywinder/following{/other_user}", "gists_url" => "https://api.github.com/users/skywinder/gists{/gist_id}", "starred_url" => "https://api.github.com/users/skywinder/starred{/owner}{/repo}", "subscriptions_url" => "https://api.github.com/users/skywinder/subscriptions", "organizations_url" => "https://api.github.com/users/skywinder/orgs", "repos_url" => "https://api.github.com/users/skywinder/repos", "events_url" => "https://api.github.com/users/skywinder/events{/privacy}", "received_events_url" => "https://api.github.com/users/skywinder/received_events", "type" => "User", "site_admin" => false }],
          ["parents",
           [{ "sha" => "7ec095e5e3caceacedabf44d0b9b10da17c92e51",
              "url" =>
               "https://api.github.com/repos/github-changelog-generator/changelog_test/commits/7ec095e5e3caceacedabf44d0b9b10da17c92e51",
              # OLD API: "https://api.github.com/repos/skywinder/changelog_test/git/commits/7ec095e5e3caceacedabf44d0b9b10da17c92e51",
              "html_url" =>
               "https://github.com/github-changelog-generator/changelog_test/commit/7ec095e5e3caceacedabf44d0b9b10da17c92e51" }]]
        ]

        expectations.each do |property, value|
          case value
          when String, Array
            expect(commit[property]).to eq(value)
          when Hash
            expect(commit[property]).to include(value)
          end
        end
      end
    end
  end

  describe "#commits" do
    context "when API is valid", :vcr do
      subject do
        fetcher.commits
      end

      it "returns commits" do
        expect(subject.last["sha"]).to eq("4c2d6d1ed58bdb24b870dcb5d9f2ceed0283d69d")
      end
    end

    context "when GitHub lists the commits of a branch", :offline do
      let(:options) { { user: "owner", project: "repo", release_branch: "main" } }
      let(:url) { "https://api.github.com/repos/owner/repo/commits?per_page=100&sha=main" }
      let(:json) { { "Content-Type" => "application/json" } }

      it "returns the commits of every page as Hashes with all their fields, newest first" do
        first_page = stub_request(:get, url).to_return(
          status: 200,
          headers: json.merge("Link" => %(<#{url}&page=2>; rel="next", <#{url}&page=2>; rel="last")),
          body: JSON.generate([{ sha: "b", commit: { author: { date: "2020-01-02T00:00:00Z" }, message: "Second" }, parents: [{ sha: "a" }] }])
        )
        second_page = stub_request(:get, "#{url}&page=2").to_return(
          status: 200,
          headers: json,
          body: JSON.generate([{ sha: "c", commit: { author: { date: "2020-01-03T00:00:00Z" }, message: "Third" }, parents: [{ sha: "b" }] },
                               { sha: "a", commit: { author: { date: "2020-01-01T00:00:00Z" }, message: "First" }, parents: [] }])
        )

        aggregate_failures do
          expect(fetcher.commits).to eq(
            [{ "sha" => "c", "commit" => { "author" => { "date" => Time.utc(2020, 1, 3) }, "message" => "Third" }, "parents" => [{ "sha" => "b" }] },
             { "sha" => "b", "commit" => { "author" => { "date" => Time.utc(2020, 1, 2) }, "message" => "Second" }, "parents" => [{ "sha" => "a" }] },
             { "sha" => "a", "commit" => { "author" => { "date" => Time.utc(2020, 1, 1) }, "message" => "First" }, "parents" => [] }]
          )
          expect(first_page).to have_been_requested.once
          expect(second_page).to have_been_requested.once
        end
      end

      it "raises the error for a moved repository when GitHub answers 301" do
        moved_to = "https://api.github.com/repositories/1/commits?per_page=100&sha=main"
        stub_request(:get, url).to_return(status: 301, headers: json, body: JSON.generate(message: "Moved Permanently", url: moved_to))

        expect { fetcher.commits }.to raise_error(GitHubChangelogGenerator::OctoFetcher::MovedPermanentlyError, moved_to)
      end

      it "aborts with the message for a wrong token when GitHub answers 401" do
        stub_request(:get, url).to_return(status: 401, headers: json, body: JSON.generate(message: "Bad credentials"))

        expect { fetcher.commits }.to raise_error(SystemExit, "Error: wrong GitHub token")
      end

      it "sleeps until the reset that GitHub reports when a page hits the rate limit, and asks for the page again" do
        stub_request(:get, "https://api.github.com/repos/owner/repo")
          .to_return(status: 200, headers: json.merge("X-RateLimit-Reset" => "4102444800"), body: JSON.generate(default_branch: "main"))
        rate_limit = stub_request(:get, "https://api.github.com/rate_limit")
                     .to_return(status: 200, headers: json.merge("X-RateLimit-Reset" => "1"), body: "{}")
        stub_request(:get, url).to_return(
          status: 200,
          headers: json.merge("Link" => %(<#{url}&page=2>; rel="last")),
          body: JSON.generate([{ sha: "b", commit: { author: { date: "2020-01-02T00:00:00Z" } } }])
        )
        second_page = stub_request(:get, "#{url}&page=2").to_return(
          { status: 403, headers: json, body: JSON.generate(message: "API rate limit exceeded for user ID 1.") },
          { status: 200, headers: json, body: JSON.generate([{ sha: "a", commit: { author: { date: "2020-01-01T00:00:00Z" } } }]) }
        )
        allow(GitHubChangelogGenerator::Helper.log).to receive(:error)
        expect_any_instance_of(Async::Task).to receive(:sleep).with(0)
        fetcher.default_branch

        commits = fetcher.commits

        aggregate_failures do
          expect(commits.map { |commit| commit["sha"] }).to eq(%w[b a])
          expect(rate_limit).to have_been_requested.once
          expect(second_page).to have_been_requested.twice
        end
      end

      context "with a start time for the commits" do
        let(:options) { { user: "owner", project: "repo", release_branch: "main", since_commit: "2020-01-01 00:00:00" } }

        it "asks GitHub for the commits since that time" do
          list = stub_request(:get, "https://api.github.com/repos/owner/repo/commits")
                 .with(query: { "per_page" => "100", "sha" => "main", "since" => "2020-01-01T00:00:00+00:00" })
                 .to_return(status: 200, headers: json, body: "[]")

          fetcher.commits

          expect(list).to have_been_requested.once
        end
      end

      context "with a GitHub Enterprise endpoint" do
        let(:options) { { user: "owner", project: "repo", release_branch: "main", github_endpoint: "https://github.example.com/api/v3/" } }

        it "asks that endpoint for the commits" do
          stub_request(:get, "https://github.example.com/api/v3/repos/owner/repo/commits?per_page=100&sha=main")
            .to_return(status: 200, headers: json, body: JSON.generate([{ sha: "a", commit: { author: { date: "2020-01-01T00:00:00Z" } } }]))

          expect(fetcher.commits.map { |commit| commit["sha"] }).to eq(["a"])
        end
      end
    end
  end

  context "when GraphQL can be used", :offline do
    def stub_rest(path, body)
      stub_request(:get, "https://api.github.com/repos/owner/repo/#{path}")
        .to_return(status: 200, headers: json, body: JSON.generate(body))
    end

    let(:options) { { user: "owner", project: "repo", token: VALID_TOKEN, graphql: true } }
    let(:graphql) { instance_double(GitHubChangelogGenerator::GraphQLFetcher) }
    let(:json) { { "Content-Type" => "application/json" } }
    let(:events_url) { "https://api.github.com/repos/owner/repo/issues/1/events?per_page=100" }

    before do
      allow(GitHubChangelogGenerator::GraphQLFetcher)
        .to receive(:new).with(an_instance_of(Octokit::Client), "owner", "repo").and_return(graphql)
    end

    describe "#fetch_events_async" do
      it "takes the events that GraphQL returns and asks the REST API for the other items" do
        issues = [{ "number" => 1 }, { "number" => 2 }]
        allow(graphql).to receive(:events).with(issues).and_return(1 => [{ "event" => "closed", "commit_id" => nil }])
        stub_rest("issues/2/events?per_page=100", [{ event: "merged", commit_id: "abc" }])

        fetcher.fetch_events_async(issues)

        expect(issues).to eq([{ "number" => 1, "events" => [{ "event" => "closed", "commit_id" => nil }] },
                              { "number" => 2, "events" => [{ "event" => "merged", "commit_id" => "abc" }] }])
      end
    end

    shared_examples_for "a run on the REST API alone" do
      it "asks the REST API for the events and creates no GraphQL fetcher" do
        stub_request(:get, events_url)
          .to_return(status: 200, headers: json, body: JSON.generate([{ event: "closed", commit_id: nil }]))
        item = { "number" => 1 }

        fetcher.fetch_events_async([item])

        aggregate_failures do
          expect(item["events"]).to eq([{ "event" => "closed", "commit_id" => nil }])
          expect(GitHubChangelogGenerator::GraphQLFetcher).not_to have_received(:new)
        end
      end
    end

    context "without a token" do
      let(:options) { { user: "owner", project: "repo", graphql: true } }

      before { stub_const("ENV", ENV.to_hash.merge("CHANGELOG_GITHUB_TOKEN" => nil, "OCTOKIT_ACCESS_TOKEN" => nil)) }

      it_behaves_like "a run on the REST API alone"
    end

    context "with a GitHub Enterprise endpoint" do
      let(:options) { { user: "owner", project: "repo", token: VALID_TOKEN, graphql: true, github_endpoint: "https://github.example.com/api/v3/" } }
      let(:events_url) { "https://github.example.com/api/v3/repos/owner/repo/issues/1/events?per_page=100" }

      it_behaves_like "a run on the REST API alone"
    end

    context "with graphql turned off" do
      let(:options) { { user: "owner", project: "repo", token: VALID_TOKEN, graphql: false } }

      it_behaves_like "a run on the REST API alone"
    end

    describe "#fetch_comments_async" do
      it "takes the comments that GraphQL returns and asks the REST API for the other pull requests" do
        prs = [{ "number" => 1 }, { "number" => 2 }]
        allow(graphql).to receive(:comments).with(prs).and_return(1 => [{ "body" => "from GraphQL" }])
        stub_rest("issues/2/comments?per_page=100", [{ body: "from REST" }])

        fetcher.fetch_comments_async(prs)

        expect(prs).to eq([{ "number" => 1, "comments" => [{ "body" => "from GraphQL" }] },
                           { "number" => 2, "comments" => [{ "body" => "from REST" }] }])
      end
    end

    it "warns and uses the REST API for the rest of the run when a GraphQL request fails" do
      allow(GitHubChangelogGenerator::GraphQLFetcher).to receive(:new).and_call_original
      graphql_request = stub_request(:post, "https://api.github.com/graphql").to_return(status: 502)
      allow(GitHubChangelogGenerator::Helper.log).to receive(:warn)
      stub_rest("issues/1/events?per_page=100", [{ event: "closed", commit_id: nil }])
      stub_rest("issues/1/comments?per_page=100", [{ body: "a comment" }])
      item = { "number" => 1 }

      fetcher.fetch_events_async([item])
      fetcher.fetch_comments_async([item])

      aggregate_failures do
        expect(item).to eq("number" => 1, "events" => [{ "event" => "closed", "commit_id" => nil }], "comments" => [{ "body" => "a comment" }])
        expect(GitHubChangelogGenerator::Helper.log).to have_received(:warn).with(/Octokit::BadGateway/)
        expect(graphql_request).to have_been_requested.once
      end
    end

    it "stops the other GraphQL requests of a call when one fails, before it warns and uses the REST API" do
      allow(GitHubChangelogGenerator::GraphQLFetcher).to receive(:new).and_call_original
      allow(GitHubChangelogGenerator::Helper.log).to receive(:warn)
      in_flight = 0
      second_made = false
      second_requested = Async::Notification.new
      stub_request(:post, "https://api.github.com/graphql").to_return do |request|
        in_flight += 1
        if request.body.include?("n51:")
          second_made = true
          second_requested.signal
          # Stays open until it is stopped. Without the stop, the guard ends the wait
          Async::Task.current.with_timeout(1) { Async::Notification.new.wait }
        else
          Async::Task.current.with_timeout(1) { second_requested.wait until second_made }
          { status: 502 }
        end
      ensure
        in_flight -= 1
      end
      in_flight_at_rest = []
      stub_request(:get, %r{\Ahttps://api\.github\.com/repos/owner/repo/issues/\d+/events\?}).to_return do
        in_flight_at_rest << in_flight
        { status: 200, headers: json, body: "[]" }
      end

      # The generator asks for the events inside a reactor
      Sync { fetcher.fetch_events_async((1..51).map { |number| { "number" => number } }) }

      aggregate_failures do
        expect(in_flight_at_rest).to eq(Array.new(51, 0))
        expect(GitHubChangelogGenerator::Helper.log).to have_received(:warn).with(/Octokit::BadGateway/)
      end
    end

    describe "#fetch_date_of_tag" do
      let(:tag) { { "name" => "v1", "commit" => { "sha" => "abc" } } }
      let(:date) { Time.utc(2020, 1, 1) }

      before { allow(fetcher).to receive(:commits).and_return([]) }

      it "returns the date GraphQL has for the commit of the tag, and asks GraphQL for the dates once" do
        allow(graphql).to receive(:tag_dates).and_return("abc" => date)

        dates = Array.new(2) { fetcher.fetch_date_of_tag(tag) }

        aggregate_failures do
          expect(dates).to eq([date, date])
          expect(graphql).to have_received(:tag_dates).once
        end
      end

      it "loads the commit list, so that a load that fails stops the run" do
        allow(graphql).to receive(:tag_dates).and_return("abc" => date)
        allow(fetcher).to receive(:commits).and_raise(Octokit::BadGateway)

        expect { fetcher.fetch_date_of_tag(tag) }.to raise_error(Octokit::BadGateway)
      end

      it "asks the REST API when GraphQL has no date for the commit" do
        allow(graphql).to receive(:tag_dates).and_return({})
        stub_rest("commits/abc", { sha: "abc", commit: { committer: { date: "2020-01-02T00:00:00Z" } } })

        expect(fetcher.fetch_date_of_tag(tag)).to eq(Time.utc(2020, 1, 2))
      end

      it "asks the REST API, and GraphQL no more, when the tag dates can't be fetched" do
        allow(graphql).to receive(:tag_dates).and_raise(StandardError)
        stub_rest("commits/abc", { sha: "abc", commit: { committer: { date: "2020-01-02T00:00:00Z" } } })

        dates = Array.new(2) { fetcher.fetch_date_of_tag(tag) }

        aggregate_failures do
          expect(dates).to eq([Time.utc(2020, 1, 2), Time.utc(2020, 1, 2)])
          expect(graphql).to have_received(:tag_dates).once
        end
      end

      context "when GitHub answers the requests for the tag dates and the commit list" do
        let(:options) { { user: "owner", project: "repo", token: VALID_TOKEN, graphql: true, release_branch: "main" } }
        let(:commits_url) { "https://api.github.com/repos/owner/repo/commits?per_page=100&sha=main" }

        before do
          allow(fetcher).to receive(:commits).and_call_original
          allow(GitHubChangelogGenerator::GraphQLFetcher).to receive(:new).and_call_original
        end

        # Answers the request for the tag dates with the given response once the commit list is asked for,
        # and the request for the commit list with the commit of the tag, committed a day after the date GraphQL has
        def stub_tag_dates_after_commit_list(tag_dates_response)
          list_requested = false
          list_requested_notification = Async::Notification.new
          stub_request(:post, "https://api.github.com/graphql").to_return do
            # When the commit list is never asked for, the guard ends the wait
            Async::Task.current.with_timeout(1) { list_requested_notification.wait until list_requested }
            tag_dates_response
          end
          stub_request(:get, commits_url).to_return do
            list_requested = true
            list_requested_notification.signal
            commit = { sha: "abc", commit: { author: { date: "2020-01-02T00:00:00Z" }, committer: { date: "2020-01-02T00:00:00Z" } }, parents: [] }
            { status: 200, headers: json, body: JSON.generate([commit]) }
          end
        end

        it "asks for the tag dates and the commit list at once, and returns the date GraphQL has" do
          refs = { pageInfo: { hasNextPage: false }, nodes: [{ target: { oid: "abc", committedDate: "2020-01-01T00:00:00Z" } }] }
          stub_tag_dates_after_commit_list(status: 200, headers: json, body: JSON.generate(data: { repository: { refs: refs } }))

          # The generator asks for the dates inside a reactor
          expect(Sync { fetcher.fetch_date_of_tag(tag) }).to eq(date)
        end

        it "warns and takes the date from the commit list when the request for the tag dates fails" do
          stub_tag_dates_after_commit_list(status: 502)
          allow(GitHubChangelogGenerator::Helper.log).to receive(:warn)

          aggregate_failures do
            expect(Sync { fetcher.fetch_date_of_tag(tag) }).to eq(Time.utc(2020, 1, 2))
            expect(GitHubChangelogGenerator::Helper.log).to have_received(:warn).with(/Octokit::BadGateway/)
          end
        end

        it "stops the request for the tag dates when the commit list fails, and raises the error of the commit list" do
          in_flight = false
          stub_request(:post, "https://api.github.com/graphql").to_return do
            in_flight = true
            # Stays open until it is stopped. Without the stop, the guard ends the wait
            Async::Task.current.with_timeout(1) { Async::Notification.new.wait }
          ensure
            in_flight = false
          end
          stub_request(:get, commits_url).to_return(status: 502, headers: json, body: "{}")

          Sync do
            expect { fetcher.fetch_date_of_tag(tag) }.to raise_error(Octokit::BadGateway)
            expect(in_flight).to be(false)
          end
        end
      end
    end
  end
end
