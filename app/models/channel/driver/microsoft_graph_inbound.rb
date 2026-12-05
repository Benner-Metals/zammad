# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

class Channel::Driver::MicrosoftGraphInbound < Channel::Driver::BaseEmailInbound

  def self.post_import_action(options)
    options[:post_import_action].presence || (ActiveModel::Type::Boolean.new.cast(options[:keep_on_server]) ? 'mark_read' : 'delete')
  end

  def self.validate_post_import_options!(options)
    action = post_import_action(options)
    raise Exceptions::UnprocessableContent, __('Invalid action after importing messages.') if %w[mark_read delete move].exclude?(action)

    return if action != 'move'

    destination = options[:move_to_folder_id]
    raise Exceptions::UnprocessableContent, __('Please select a destination folder.') if destination.blank?
    raise Exceptions::UnprocessableContent, __('The destination folder must differ from the source folder.') if destination == (options[:folder_id].presence || 'inbox')
  end

  # Fetches emails from Microsfot 365 account via Graph API
  #
  # @param options [Hash]
  # @option options [Bool, String] :keep_on_server
  # @option options [String] :folder_id to fetch emails from
  # @option options [String] :user to login with
  # @option options [String] :shared_mailbox optional
  # @option options [String] :password Graph API access token
  # @option options [String] :auth_type must be XOAUTH2
  # @param channel [Channel]
  #
  # @return [Hash]
  #
  #  {
  #    result: 'ok',
  #    fetched: 123,
  #    notice: 'e. g. message about to big emails in mailbox',
  #  }
  #
  # @example
  #
  #  params = {
  #    user: 'xxx@zammad.onmicrosoft.com',
  #    password: 'xxx',
  #    shared_mailbox: 'yyy@zammad.onmicrosoft.com',
  #    keep_on_server: true,
  #    auth_type: 'XOAUTH2'
  #  }
  #
  #  channel = Channel.last
  #  instance = Channel::Driver::MicrosoftGraphInbound.new
  #  result = instance.fetch(params, channel)
  def fetch(...) # rubocop:disable Lint/UselessMethodDefinition
    # fetch() method is defined in superclass, but options are subclass-specific,
    #   so define it here for documentation purposes.
    super
  end

  # Checks if mailbox has any messages.
  # It does not check if email is Zammad verification email or not like other drivers due to Graph API limitations.
  # X-Zammad-Verify and X-Zammad-Ignore headers are removed from mails sent via Graph API.
  # Thus it's not possible to verify Graph API connection by sending email with such header to yourself.
  def check_configuration(options)
    setup_connection(options)

    _collection, count_all = messages_iterator(false, options)

    Rails.logger.info '  - check only mode, fetch no emails'

    {
      result:           'ok',
      content_messages: count_all,
    }
  end

  def verify_transport(_options, _verify_string)
    raise 'Microsoft Graph email channel is never verified. Thus this method is not implemented.' # rubocop:disable Zammad/DetectTranslatableString
  end

  def fetch_single_message(message_id, count, count_all)
    message_meta = message_details(message_id)
    return MessageResult.new(success: false) if !message_meta

    message_validator = MessageValidator.new(message_meta[:headers], message_meta[:size])

    # ignore fresh verify messages
    if message_validator.fresh_verify_message?
      Rails.logger.info "  - ignore message #{count}/#{count_all} - because message has a verify message"

      return MessageResult.new(success: false)
    end

    track_move = @post_import_action == 'move' || message_id == pending_move_id
    if !track_move && message_validator.already_imported?(@keep_on_server, @channel)
      post_import_message(message_id)
      Rails.logger.info "Ignore message #{count}/#{count_all}, because message message id already imported. Graph API Message ID: #{message_id}."

      return MessageResult.new(success: false)
    end

    # Some stores omit the size property. In that case use the downloaded message once.
    if message_meta[:size].nil?
      msg = fetch_raw_message(message_id, count, count_all)
      message_validator = MessageValidator.new(message_meta[:headers], msg.bytesize)
    end

    if (too_large = message_validator.too_large?)
      return handle_oversized_message(message_id, message_meta, msg, too_large, count, count_all, track_move)
    end

    msg ||= fetch_raw_message(message_id, count, count_all)
    if track_move
      return complete_move(message_id, move_receipt(message_id, msg)) do
        process(@channel, msg, false)
        MessageResult.new(success: true)
      end
    end

    process(@channel, msg, false)
    post_import_message(message_id)
    MessageResult.new(success: true)
  end

  def messages_iterator(keep_on_server, options)
    verify_move_folders!(options) if @post_import_action == 'move'

    if options[:folder_id].present?
      folder_id = options[:folder_id]
      verify_folder!(folder_id, options) if @post_import_action != 'move'
    end

    # Taking first page of messages only effectivelly applies 1000-messages-in-one-go limit
    messages_details = @graph.list_messages(unread_only: keep_on_server, folder_id:, follow_pagination: false)

    ids = messages_details.fetch(:items).pluck(:id)
    pending = pending_move_id
    ids.unshift(pending).uniq! if pending
    count = messages_details.fetch(:total_count)

    [ids, count]
  rescue MicrosoftGraph::ApiError => e
    Rails.logger.error "Unable to list emails from Microsoft Graph server (#{options[:user]}): #{e.inspect}"
    raise e
  end

  private

  def process_with_timeout(channel, msg)
    return super if @post_import_action != 'move' && pending_move_id.blank?

    # The parser rescues failures outside this savepoint; partial imports must roll back first.
    Channel.transaction(requires_new: true) { super }
  end

  def message_details(message_id)
    @graph.get_message_basic_details(message_id)
  rescue MicrosoftGraph::ApiError => e
    raise if e.error_code != 'ErrorItemNotFound' || message_id != pending_move_id

    clear_pending_move!
    nil
  end

  def clear_pending_move!
    @channel.preferences.delete(:microsoft_graph_pending_move)
    persist_move_receipt!
  rescue
    @channel.reload
    raise
  end

  def persist_move_receipt!
    # Receipt writes must not run email-address cleanup for every imported message.
    saved = @channel.update_column(:preferences, @channel.preferences) # rubocop:disable Rails/SkipsModelValidations
    raise ActiveRecord::RecordNotSaved if !saved
  end

  def pending_move_id
    return if !@channel

    pending = @channel.preferences[:microsoft_graph_pending_move]
    return if pending.blank?

    return if pending.slice(*move_context.keys) != move_context

    pending[:message_id]
  end

  def fetch_raw_message(message_id, count, count_all)
    @graph.get_raw_message(message_id)
  rescue MicrosoftGraph::ApiError => e
    Rails.logger.error "Unable to fetch email #{count}/#{count_all} from Microsoft Graph server (#{@options[:user]}). Graph API Message ID: #{message_id}. #{e.inspect}"
    raise e
  end

  def oversized_message_headers_and_size(message_id, message_meta, raw_message, count, count_all)
    return [raw_message] if raw_message

    headers = message_meta[:headers].presence || oversized_message_sender_headers(message_id, count, count_all)

    # The values may hold line breaks, which would start further headers.
    [headers.map { |name, value| "#{name}: #{value.to_s.gsub(%r{[\r\n]+}, ' ')}" }.join("\r\n"), message_meta[:size]]
  end

  # A message that never passed SMTP, e.g. one sent within the tenant, has no internet message headers.
  def oversized_message_sender_headers(message_id, count, count_all)
    details = @graph.get_message_sender_details(message_id)

    {
      'From'       => oversized_message_sender(details),
      'Subject'    => details[:subject],
      'Message-ID' => details[:message_id],
    }.compact_blank
  rescue MicrosoftGraph::ApiError => e
    Rails.logger.error "Unable to fetch sender of email #{count}/#{count_all} from Microsoft Graph server (#{@options[:user]}). Graph API Message ID: #{message_id}. #{e.inspect}"
    raise e
  end

  # The sender address of a message from within the tenant may be an Exchange legacy DN, which is no email address to reply to.
  def oversized_message_sender(details)
    return if details[:from_address].blank?

    Channel::EmailBuild.recipient_line(details[:from_name], details[:from_address])
  rescue Mail::Field::ParseError
    nil
  end

  def oversized_move_receipt(message_id, meta, raw)
    pending = @channel.preferences[:microsoft_graph_pending_move]
    if pending&.key?(:sha256) && message_id == pending_move_id
      # Older builds stored only a MIME digest. Check that one outstanding move in its original format.
      digest = raw ? Digest::SHA256.hexdigest(raw) : @graph.get_raw_message_sha256(message_id)
      return pending if pending[:sha256] == digest

      # The content was replaced. Future polls need not stream the obsolete digest again.
      clear_pending_move!
    end

    return move_context.merge(message_id:, graph_version: meta[:version]) if meta[:version].present?

    move_receipt(message_id, raw) if raw
  end

  def handle_oversized_message(message_id, meta, raw, too_large, count, count_all, track_move)
    receipt = oversized_move_receipt(message_id, meta, raw) if track_move
    if receipt && receipt == @channel.preferences[:microsoft_graph_pending_move]
      post_import_message(message_id)
      clear_pending_move!
      return MessageResult.new(success: false)
    end

    reject = Setting.get('postmaster_send_reject_if_mail_too_large') == true
    reason = reject ? 'because message is too large, replying as postmaster' : 'because message is too large'
    info = "  - ignore message #{count}/#{count_all} - #{reason} (is:#{too_large[0]} MB/max:#{too_large[1]} MB) - Graph API Message ID: #{message_id}"
    Rails.logger.info info
    if !reject
      return MessageResult.new(success: false, after_action: [:too_large_ignored, "#{info}\n"])
    end

    # A header-only rejection needs a Graph version to distinguish a changed item on a move retry.
    if track_move && !receipt
      raise __('Microsoft Graph did not return the version of the oversized message.')
    end

    process_oversized_mail(@channel, *oversized_message_headers_and_size(message_id, meta, raw, count, count_all))
    result = MessageResult.new(success: true, after_action: [:notice, "#{info}\n"])
    return complete_move(message_id, receipt) { result } if track_move

    post_import_message(message_id)
    result
  end

  def complete_move(message_id, receipt)
    result = Channel.transaction do
      if @channel.preferences[:microsoft_graph_pending_move] == receipt
        MessageResult.new(success: false)
      else
        processed = yield
        @channel.preferences[:microsoft_graph_pending_move] = receipt
        persist_move_receipt!
        processed
      end
    end

    post_import_message(message_id)
    clear_pending_move!
    result
  rescue
    @channel.reload
    raise
  end

  def move_receipt(message_id, msg)
    move_context.merge(message_id:, sha256: Digest::SHA256.hexdigest(msg))
  end

  def move_context
    {
      mailbox:       (@options[:shared_mailbox].presence || @options[:user]).downcase,
      cloud:         @options[:cloud].presence || 'global',
      client_tenant: @channel.options.dig(:auth, :client_tenant).presence,
    }.with_indifferent_access
  end

  def verify_move_folders!(options)
    source = verify_folder!(options[:folder_id].presence || 'inbox', options)
    destination = verify_folder!(options[:move_to_folder_id], options)
    return if source[:id] != destination[:id]

    raise Exceptions::UnprocessableContent, __('The destination folder must differ from the source folder.')
  end

  def post_import_message(message_id)
    case @post_import_action
    when 'move'
      @graph.move_message(message_id, @options[:move_to_folder_id])
    when 'mark_read'
      @graph.mark_message_as_read(message_id)
    else
      @graph.delete_message(message_id)
    end
  rescue MicrosoftGraph::ApiError => e
    Rails.logger.error "Unable to complete #{@post_import_action} for Microsoft Graph message #{message_id} (#{@options[:user]}). #{e.inspect}"
    raise
  end

  def setup_connection(options)
    self.class.validate_post_import_options!(options)
    @post_import_action = self.class.post_import_action(options)
    @keep_on_server = @post_import_action == 'mark_read'

    access_token = options[:password]
    mailbox      = options[:shared_mailbox].presence || options[:user]

    setup_connection_server_log(options)

    @graph = MicrosoftGraph.new(access_token:, mailbox:, cloud: options[:cloud])
  end

  def setup_connection_server_log(options)
    mailbox = options[:shared_mailbox].presence || options[:user]
    config  = [
      *("folder_id=#{options[:folder_id]}" if options[:folder_id].present?),
      "keep_on_server=#{options[:keep_on_server]}",
    ]

    Rails.logger.info "fetching Microsoft Graph (#{mailbox} #{config.join(',')})"
  end

  def verify_folder!(id, options)
    @graph.get_message_folder_details(id)
  rescue MicrosoftGraph::ApiError => e
    raise e if %w[ErrorInvalidIdMalformed ErrorItemNotFound].exclude?(e.error_code)

    Rails.logger.error "Unable to fetch email from folder at Microsoft Graph/#{options[:user]} Folder does not exist: #{id}"
    raise "Microsoft Graph email folder does not exist: #{id}. #{e.message}"
  end
end
