# frozen_string_literal: true

require "github_changelog_generator/generator/generator"

RSpec.describe GitHubChangelogGenerator::Generator do
  let(:header) { "# Changelog" }
  let(:generator) { described_class.new({ header: header }) }
  let(:content) do
    <<~'BASE'
      ## [1.3.10](https://github.com/xxx/yyy/tree/1.3.10) (2015-03-18)

      [Full Changelog](https://github.com/xxx/yyy/compare/1.3.9...1.3.10)

      **Fixed bugs:**


    BASE
  end
  let(:footer) do
    <<~CREDIT
      \\* *This Changelog was automatically generated \
      by [github_changelog_generator]\
      (https://github.com/github-changelog-generator/github-changelog-generator)*
    CREDIT
  end

  context "when the given base file has previously appended template messages" do
    describe "#remove_old_fixed_string" do
      it "removes old template headers and footers" do
        log = +"#{header}\n\n#{header}\n#{header}#{content}\n\n#{footer}\n#{footer}#{footer}"

        expect(generator.send(:remove_old_fixed_string, log)).to eq content
      end
    end
  end

  context "when plain contents string was given" do
    describe "#insert_fixed_string" do
      it "append template messages at header and footer" do
        log = String.new(content)
        ans = "#{header}\n\n#{content}\n\n#{footer}"

        expect(generator.send(:insert_fixed_string, log)).to eq ans
      end
    end
  end

  describe "#add_first_occurring_tag_to_prs" do
    def sha(num)
      base = num.to_s
      pad_length = 40 - base.length
      "#{'a' * pad_length}#{base}"
    end

    let(:release_branch_name) { "release" }
    let(:generator) { described_class.new({ release_branch: release_branch_name }) }
    let(:fake_fetcher) do
      instance_double(GitHubChangelogGenerator::OctoFetcher,
                      fetch_tag_shas: nil,
                      fetch_comments_async: nil)
    end

    before do
      allow(fake_fetcher)
        .to receive(:commits_in_branch).with(release_branch_name)
                                       .and_return([sha(1), sha(2), sha(3), sha(4)])
      allow(GitHubChangelogGenerator::OctoFetcher).to receive(:new).and_return(fake_fetcher)
    end

    it "associates prs to the oldest tag containing the merge commit" do
      prs = [{ "number" => "23", "events" => [{ "event" => "merged", "commit_id" => sha(2) }] }]
      tags = [
        { "name" => "newer2.0", "shas_in_tag" => [sha(1), sha(2), sha(3)] },
        { "name" => "older1.0", "shas_in_tag" => [sha(1), sha(2)] }
      ]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to eq "older1.0"

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).not_to have_received(:fetch_comments_async)
      end
    end

    it "detects prs merged in the release branch" do
      prs = [{ "number" => "23", "events" => [{ "event" => "merged", "commit_id" => sha(4) }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to be_nil

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).not_to have_received(:fetch_comments_async)
      end
    end

    it "detects closed prs marked as rebased in a tag" do
      prs = [{ "number" => "23", "comments" => [{ "body" => "rebased commit: #{sha(2)}" }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to eq "v1.0"

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).to have_received(:fetch_comments_async)
      end
    end

    it "detects closed prs marked as rebased in the release branch" do
      prs = [{ "number" => "23", "comments" => [{ "body" => "rebased commit: #{sha(4)}" }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to be_nil

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).to have_received(:fetch_comments_async)
      end
    end

    it "leaves prs merged in another branch" do
      prs = [{ "number" => "23", "events" => [{ "event" => "merged", "commit_id" => sha(5) }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to eq prs
        expect(prs.first["first_occurring_tag"]).to be_nil

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).to have_received(:fetch_comments_async)
      end
    end

    it "detects prs merged elsewhere and marked as rebased in a tag" do
      prs = [{ "number" => "23",
               "events" => [{ "event" => "merged", "commit_id" => sha(5) }],
               "comments" => [{ "body" => "rebased commit: #{sha(2)}" }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to eq "v1.0"

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).to have_received(:fetch_comments_async)
      end
    end

    it "detects prs merged elsewhere and marked as rebased in the release branch" do
      prs = [{ "number" => "23",
               "events" => [{ "event" => "merged", "commit_id" => sha(5) }],
               "comments" => [{ "body" => "rebased commit: #{sha(4)}" }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      prs_left = generator.send(:add_first_occurring_tag_to_prs, tags, prs)

      aggregate_failures do
        expect(prs_left).to be_empty
        expect(prs.first["first_occurring_tag"]).to be_nil

        expect(fake_fetcher).to have_received(:fetch_tag_shas)
        expect(fake_fetcher).to have_received(:fetch_comments_async)
      end
    end

    it "raises an error for closed prs marked as rebased to an unknown commit" do
      prs = [{ "number" => "23", "comments" => [{ "body" => "rebased commit: #{sha(5)}" }] }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      expect { generator.send(:add_first_occurring_tag_to_prs, tags, prs) }
        .to raise_error StandardError, "PR 23 has a rebased SHA comment but that SHA was not found in the release branch or any tags"
    end

    it "raises an error for prs without merge event or rebase comment" do
      prs = [{ "number" => "23" }]
      tags = [{ "name" => "v1.0", "shas_in_tag" => [sha(1), sha(2)] }]

      expect { generator.send(:add_first_occurring_tag_to_prs, tags, prs) }
        .to raise_error StandardError, "No merge sha found for PR 23 via the GitHub API"
    end
  end

  describe "#fetch_issues_and_pr" do
    let(:generator) do
      described_class.new({ issues: true, pulls: true, add_issues_wo_labels: true, add_pr_wo_labels: true })
    end
    let(:issue) do
      { "number" => 1, "labels" => [], "closed_at" => Time.utc(2020, 1, 2),
        "events" => [{ "event" => "closed", "commit_id" => "closing commit" }] }
    end
    let(:pull_request) do
      { "number" => 2, "labels" => [], "pull_request" => {},
        "events" => [{ "event" => "merged", "commit_id" => "merge commit" }] }
    end
    let(:fake_fetcher) do
      instance_double(GitHubChangelogGenerator::OctoFetcher,
                      fetch_closed_issues_and_pr: [[issue], [pull_request]],
                      fetch_closed_pull_requests: [{ "number" => 2, "merged_at" => Time.utc(2020, 1, 3) }],
                      fetch_events_async: nil,
                      fetch_tag_shas: nil,
                      default_branch: "master",
                      commits_in_branch: ["merge commit"])
    end

    before do
      allow(fake_fetcher).to receive(:fetch_commit).with("closing commit")
                                                   .and_return("commit" => { "author" => { "date" => Time.utc(2020, 1, 1) } })
      allow(GitHubChangelogGenerator::OctoFetcher).to receive(:new).and_return(fake_fetcher)
      generator.sorted_tags = []
    end

    it "dates an issue by the commit that closed it and looks up no commit for a pull request" do
      generator.send(:fetch_issues_and_pr)

      aggregate_failures do
        expect(issue["actual_date"]).to eq Time.utc(2020, 1, 1)
        expect(fake_fetcher).to have_received(:fetch_commit).once
      end
    end
  end
end
