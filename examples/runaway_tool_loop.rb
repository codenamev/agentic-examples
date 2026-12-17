# frozen_string_literal: true

# Runaway Tool Loop: give a model a tool and it may never stop using
# it. The carrier API answers "still in transit", the model asks
# again, the carrier says it again - and every round is a billed
# request. agentic (since 0.3.0) caps tool rounds per task by default
# (25; `tool_rounds` in the config, AGENTIC_TOOL_ROUNDS in the shell),
# the real RubyLLM chat enforces it, and running out fails the task with
# Errors::ToolRoundLimitError - which is never retried, because a
# retry would buy the same rounds again.
#
# The model is the one stand-in: a scripted endpoint (WebMock, at an
# unroutable .test host) that reads the conversation and either asks
# for the tool or answers. Everything between it and the plan - the
# Agent, LlmClient, RubyLLM's tool loop, the cap - is the real stack.
#
#   bundle exec ruby examples/runaway_tool_loop.rb
#
# Runs offline; exits 1 unless the looping task fails at exactly the
# cap with no retry while the well-behaved task completes.

require "bundler/setup"
require "agentic"
require "ruby_llm"
require "webmock"
require "json"

Agentic.logger.level = :fatal
WebMock.enable!
WebMock.disable_net_connect! # offline, and provably so

CAP = 4
BILLED = Hash.new(0) # model requests per order, as the provider would invoice
LOOKUPS = Hash.new(0) # tool calls that actually ran

class TrackParcel < RubyLLM::Tool
  description "Asks the carrier where an order is"
  parameter :order_id, description: "Order id"

  def execute(order_id:)
    LOOKUPS[order_id] += 1
    (order_id == "3") ? "order 3: delivered to the porch" : "order #{order_id}: still in transit"
  end
end

# The scripted model: OpenAI's Responses API shape, which RubyLLM's
# :openai provider speaks. Order 3's
# carrier answers, so after one lookup the model replies. Order 7's
# carrier never does, and this model keeps asking - the runaway.
def scripted_model(request)
  body = request.body
  order = body[/order (\d+)\?/, 1]
  BILLED[order] += 1
  usage = {input_tokens: 120, output_tokens: 12, total_tokens: 132}
  output = if order == "3" && body.include?("delivered to the porch")
    [{type: "message", id: "m1", role: "assistant",
      content: [{type: "output_text", text: "Order 3 was delivered to the porch."}]}]
  else
    [{type: "function_call", id: "fc#{BILLED[order]}", call_id: "call#{BILLED[order]}",
      name: "track_parcel", arguments: {order_id: order}.to_json}]
  end
  {status: 200, headers: {"Content-Type" => "application/json"},
   body: {id: "r#{order}", object: "response", model: "scripted-1", status: "completed",
          output: output, usage: usage}.to_json}
end

WebMock.stub_request(:post, %r{\Ahttps://llm\.example\.test/v1/}).to_return { |req| scripted_model(req) }

Agentic.configure do |c|
  c.access_token = "offline"
  c.api_base_url = "https://llm.example.test/v1"
  c.tools = [TrackParcel]
  c.tool_rounds = CAP
end

support_agent = Agentic::Agent.build do |a|
  a.name = "support desk"
  a.instructions = "Answer where the customer's order is. Use track_parcel."
  a.llm_client = Agentic::LlmClient.new(Agentic::LlmConfig.new(model: "scripted-1", provider: :openai))
end

# Generous retries ON PURPOSE, naming the very error: the error's own
# retryable? verdict outranks the list.
orchestrator = Agentic::PlanOrchestrator.new(concurrency_limit: 1,
  retry_policy: {max_retries: 3, retryable_errors: ["Agentic::Errors::ToolRoundLimitError"], backoff_strategy: :none})
tasks = %w[3 7].to_h do |order|
  task = Agentic::Task.new(description: "Where is order #{order}?",
    agent_spec: {"name" => "support desk", "instructions" => "scripted model behind a real RubyLLM chat"})
  orchestrator.add_task(task, agent: support_agent)
  [order, task]
end
result = orchestrator.execute_plan

found = result.results[tasks["3"].id]
runaway = result.results[tasks["7"].id]
failure = runaway.failure

puts "RUNAWAY TOOL LOOP (tool_rounds: #{CAP})"
puts
puts "  order 3: #{found.output.inspect}"
puts "    #{BILLED["3"]} model requests, #{LOOKUPS["3"]} carrier lookup"
puts "  order 7: #{failure&.type}"
puts "    #{BILLED["7"]} model requests, #{LOOKUPS["7"]} carrier lookups, then the cap"
puts "    retryable? #{failure.respond_to?(:retryable?) ? failure.retryable?.inspect : "n/a"} (max_retries was 3)"
puts "  plan: #{result.status}"
puts

failures = []
failures << "order 3 should have been answered" unless found&.successful? && found.output.to_s.include?("porch")
failures << "order 7 should fail with ToolRoundLimitError" unless failure&.type.to_s.end_with?("ToolRoundLimitError")
failures << "order 7 billed #{BILLED["7"]} requests, cap is #{CAP}" unless BILLED["7"] == CAP
failures << "a retry bought the rounds again" if BILLED["7"] > CAP
failures << "plan should be a partial failure" unless result.status == :partial_failure

puts "  the bill is the argument: order 7 cost exactly #{BILLED["7"]} requests and"
puts "  not one more, though the retry policy offered #{3 * CAP} more - the error"
puts "  carries its own verdict (not retryable) and that outranks the list."
puts "  the cap is per task, so order 3 never noticed. 25 rounds is the"
puts "  default; a task that genuinely needs more is a task to split, and"
puts "  `tool_rounds = nil` is there for when you have decided otherwise."
puts "  failures: #{failures.empty? ? "none" : failures.join("; ")}"
exit(failures.empty? ? 0 : 1)
