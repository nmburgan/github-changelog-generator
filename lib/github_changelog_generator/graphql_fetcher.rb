# frozen_string_literal: true

require "json"
require "time"
require "async"

module GitHubChangelogGenerator
  # A Fetcher responsible for requests to GitHub's GraphQL API. It gets in one request
  # what the REST API returns for one item per request, and returns it in the shape of the REST data
  #
  # Example:
  # fetcher = GitHubChangelogGenerator::GraphQLFetcher.new(client, user, project)
  class GraphQLFetcher
    PER_PAGE_NUMBER = 100
    # GitHub stops a request after 10 seconds. 100 items took about 4, so 50 stay well below that
    MAXIMUM_ITEMS_PER_REQUEST = 50

    # @param [Octokit::Client] client
    # @param [String] user GitHub username
    # @param [String] project GitHub project
    def initialize(client, user, project)
      @client = client
      @user = user
      @project = project
    end

    # Fetch the date of the commit behind every tag
    #
    # @return [Hash] committer date of each tagged commit, by commit SHA
    def tag_dates
      tags_query = <<~GRAPHQL
        query($owner: String!, $name: String!, $cursor: String) {
          repository(owner: $owner, name: $name) {
            refs(refPrefix: "refs/tags/", first: #{PER_PAGE_NUMBER}, after: $cursor) {
              pageInfo { hasNextPage endCursor }
              nodes { target { ...Dated ... on Tag { target { ...Dated } } } }
            }
          }
        }
        fragment Dated on Commit { oid committedDate }
      GRAPHQL
      dates = {}
      cursor = nil
      loop do
        refs = query(tags_query, cursor: cursor)["refs"]
        refs["nodes"].each do |ref|
          # An annotated tag wraps its commit, a lightweight tag is the commit
          commit = ref["target"]["target"] || ref["target"]
          dates[commit["oid"]] = Time.iso8601(commit["committedDate"]).utc if commit["committedDate"]
        end
        return dates unless refs["pageInfo"]["hasNextPage"]

        cursor = refs["pageInfo"]["endCursor"]
      end
    end

    # Fetch the closed event of issues and the merged event of PRs
    #
    # @param [Array] issues
    # @return [Hash] events in the shape of the REST API, by issue number. Issues without such an event are left out
    def events(issues)
      selection = <<~GRAPHQL
        {
          ... on Issue {
            closedEvents: timelineItems(itemTypes: [CLOSED_EVENT], last: 1) {
              nodes { ... on ClosedEvent { closer { ... on Commit { oid } } } }
            }
          }
          ... on PullRequest {
            mergedEvents: timelineItems(itemTypes: [MERGED_EVENT], last: 1) {
              nodes { ... on MergedEvent { commit { oid } } }
            }
          }
        }
      GRAPHQL
      batched(issues, "issueOrPullRequest", selection).each_with_object({}) do |(number, node), found|
        if (closed = node.dig("closedEvents", "nodes", 0))
          # The closer only has an oid when it is a commit
          found[number] = [{ "event" => "closed", "commit_id" => closed.dig("closer", "oid") }]
        elsif (commit = node.dig("mergedEvents", "nodes", 0, "commit"))
          found[number] = [{ "event" => "merged", "commit_id" => commit["oid"] }]
        end
      end
    end

    # Fetch comments for PRs
    #
    # @param [Array] prs The array of PRs.
    # @return [Hash] comments by PR number. PRs with more comments than one request returns are left out
    def comments(prs)
      selection = "{ comments(first: #{PER_PAGE_NUMBER}) { pageInfo { hasNextPage } nodes { body } } }"
      batched(prs, "pullRequest", selection).each_with_object({}) do |(number, node), found|
        found[number] = node["comments"]["nodes"] unless node["comments"]["pageInfo"]["hasNextPage"]
      end
    end

    private

    # Query one repository field per item. GitHub has no list of events or comments
    # for chosen numbers, so each item becomes a field of its own in the query.
    # The requests for all items go out at once
    #
    # @param [Array] items issues or pull requests
    # @param [String] field repository field that takes a number
    # @param [String] selection what to select on that field
    # @return [Hash] GitHub's answer for each item, by number
    def batched(items, field, selection)
      slices = items.map { |item| Integer(item["number"]) }.each_slice(MAXIMUM_ITEMS_PER_REQUEST).to_a
      Sync do |task|
        requests = slices.map do |numbers|
          fields = numbers.map { |number| "n#{number}: #{field}(number: #{number}) #{selection}" }
          task.async { query("query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { #{fields.join(' ')} } }") }
        end
        slices.zip(requests).each_with_object({}) do |(numbers, request), nodes|
          repository = request.wait
          numbers.each { |number| nodes[number] = repository["n#{number}"] }
        end
      ensure
        # No request outlives the call, also when one fails
        requests.each(&:stop)
      end
    end

    # @param [String] text
    # @param [Hash] variables
    # @return [Hash] the repository part of GitHub's answer
    def query(text, variables = {})
      # Octokit moves a hash key named query into the URL, so the body goes out as text
      @client.post("graphql", JSON.generate(query: text, variables: variables.merge(owner: @user, name: @project)))
      response = JSON.parse(@client.last_response.body)
      raise StandardError, response["errors"].map { |error| error["message"] }.join(", ") if response["errors"]

      response["data"]["repository"]
    end
  end
end
