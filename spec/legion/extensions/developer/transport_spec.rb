# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/local'
require 'legion/extensions/helpers/segments'
require 'legion/extensions/helpers/transport'
require 'legion/extensions/helpers/logger'
require 'legion/extensions/developer/transport'

RSpec.describe Legion::Extensions::Developer::Transport do
  it 'keeps the ordinary topic exchange and the native generated fanout DLX distinct' do
    channel = instance_double(Bunny::Channel, exchange_declare: true, register_exchange: nil, record_exchange: nil)
    allow(Legion::Transport::Connection).to receive(:channel).and_return(channel)
    allow(Legion::Transport::Connection).to receive(:with_binding_channel).and_yield(channel)
    allow(Legion::Transport::Connection::Recovery).to receive(:retain_declaration)

    described_class.auto_create_dlx_exchange
    exchange = Legion::Extensions::Developer::Transport::Exchanges::Developer.new
    dlx = Legion::Extensions::Developer::Transport::Exchanges::Dlx.new

    expect([exchange.name, exchange.type, exchange.durable?]).to eq(['lex.developer', 'topic', true])
    expect([dlx.name, dlx.type, dlx.durable?]).to eq(['lex.developer.dlx', 'fanout', true])
  end

  it 'uses the native builder and router to deliver each supported key to exactly its intended queue' do
    owner = instance_double(Bunny::Channel, open?: true)
    deliveries = []
    allow(Legion::Transport::Connection).to receive(:with_binding_channel).and_yield(owner)
    allow(described_class).to receive(:bind) do |from, to, routing_key:, **|
      exchange = Object.const_get(from, false).allocate.exchange_name
      name = Object.const_get(to, false).allocate.queue_name
      queue = Legion::Transport::Local.declare_queue(name: name, owner: owner)
      Legion::Transport::Local.bind(queue: queue, exchange_name: exchange, routing_key: routing_key)
      Legion::Transport::Local.add_subscription(queue: queue) { |message| deliveries << [name, message.routing_key] }
    end

    described_class.build_e_to_q(described_class.e_to_q)
    {
      'lex.developer.runners.developer.implement'            => 'lex.developer.runners.developer',
      'lex.developer.runners.developer.incorporate_feedback' => 'lex.developer.runners.feedback',
      'lex.developer.runners.feedback.incorporate_feedback'  => 'lex.developer.runners.feedback',
      'lex.developer.runners.feedback.other'                 => 'lex.developer.runners.feedback',
      'lex.developer.runners.ship.finalize'                  => 'lex.developer.runners.ship',
      'lex.developer.runners.ship.other'                     => 'lex.developer.runners.ship'
    }.each do |key, queue|
      deliveries.clear
      Legion::Transport::Local.publish('lex.developer', key, '{}', implicit_queue: false)
      expect(deliveries).to eq([[queue, key]])
    end
  ensure
    Legion::Transport::Local.reset!
  end
end
