# frozen_string_literal: true

require 'json'

require 'posthog/email_error'

module PostHog
  # The recipients of one {Emails#batch} call, sent in one request, and what PostHog answered.
  #
  # @api private
  class EmailBatch
    MAX_RECIPIENTS = 100
    UNCONFIRMED_CODES = %w[idempotency_key_in_flight delivery_unavailable api_error].freeze
    RESEND_FIX = 'Send it again with the same idempotency_key within 24 hours of the first request that used it, so ' \
                 'it goes out once.'
    BATCH_RESEND_FIX = 'Send each recipient again with the same idempotency_key within 24 hours of the first request ' \
                       'that used it, so each email goes out once.'
    # The email the batch would have sent to one recipient, as emails.send takes it.
    TEMPLATE_EMAIL = "the same template_id, to and distinct_id, and its template_data merged over the batch's " \
                     'template_data at the top level'
    CODE_EMAIL = "the batch's content and the same to and distinct_id"
    UNAVAILABLE_DETAIL = "Batch sends aren't available for this project, so PostHog sent no email of this request."
    NO_TEMPLATE = {
      'code' => 'not_found',
      'detail' => "PostHog found no template with this ID, or batch sends aren't available for this project, so it " \
                  'sent no email of this request.',
      'fix' => "Check template_id. If it's right, send each recipient on its own with emails.send until batch sends " \
               "are available, with its idempotency_key and #{TEMPLATE_EMAIL}."
    }.freeze
    NO_CODE_BATCH = {
      'code' => 'not_found',
      'detail' => "Batch sends, or sends from code, aren't available for this project, so PostHog sent no email of " \
                  'this request.',
      'fix' => 'If this project can send email from code, send each recipient on its own with emails.send until ' \
               "batch sends are available, with its idempotency_key and #{CODE_EMAIL}."
    }.freeze
    KEY_CONFLICT_FIX = 'An earlier request holds this idempotency_key. Check what it sent before you send this email ' \
                       'again, and read its message ID with emails.get if it has one.'
    TOO_LARGE = {
      'code' => 'content_too_large',
      'detail' => 'PostHog refused the batch as too large, so no email was sent.',
      'fix' => 'Split the recipients into smaller batches.'
    }.freeze
    SMALLER_FIX = 'Make the email smaller, such as its template_data.'
    MAY_HAVE_GONE_OUT = "so some of its emails may have gone out: read each recipient's result."
    EARLIER_REFUSED = 'PostHog refused a retry of this batch with %s. An earlier attempt may have queued it, ' \
                      "#{MAY_HAVE_GONE_OUT}".freeze
    EARLIER_CLOSED = 'The PostHog client shut down before a retry of this batch. An earlier attempt may have queued ' \
                     "it, #{MAY_HAVE_GONE_OUT}".freeze
    UNCONFIRMED_BATCH = "PostHog didn't confirm the emails of this batch (%s), so they may still go out: read each " \
                        "recipient's result."
    RESULT_DEFAULTS = { message_id: nil, replayed: false, error: nil }.freeze
    private_constant :UNCONFIRMED_CODES, :RESEND_FIX, :BATCH_RESEND_FIX, :MAY_HAVE_GONE_OUT, :EARLIER_REFUSED,
                     :EARLIER_CLOSED, :UNCONFIRMED_BATCH, :TEMPLATE_EMAIL, :CODE_EMAIL, :UNAVAILABLE_DETAIL,
                     :NO_TEMPLATE, :NO_CODE_BATCH, :KEY_CONFLICT_FIX, :TOO_LARGE, :SMALLER_FIX, :RESULT_DEFAULTS

    Member = Struct.new(:index, :to, :idempotency_key, :wire, keyword_init: true)

    attr_reader :body

    # @param shared [Hash] The batch's email without its recipients.
    # @param members [Array<Member>] Every recipient, with its JSON as the request carries it. The body takes it
    #   over, so each member's +wire+ is +nil+ afterwards.
    # @param parse_warnings [#call] Turns a reply's warnings into {Emails::Warning}s.
    # @param reply_error [#call] Turns a refused reply into an {EmailError}.
    def initialize(shared, members, parse_warnings:, reply_error:)
      @members = members
      @parse_warnings = parse_warnings
      @reply_error = reply_error
      @warnings = []
      @maybe_queued = false
      @attempt_error = nil
      @first_cause = nil
      @template_form = shared.key?(:template_id)
      head = JSON.generate(shared.merge(recipients: [])).delete_suffix(']}')
      # A buffer of the exact size, and each recipient's JSON dropped once copied, so the request body is the only copy
      # of the batch through every retry.
      size = head.bytesize + members.sum { |member| member.wire.bytesize + 1 } + 1
      @body = String.new(head, capacity: size, encoding: Encoding::UTF_8)
      members.each_with_index do |member, index|
        @body << ',' unless index.zero?
        @body << member.wire
        member.wire = nil
      end
      @body << ']}'
    end

    # @return [Emails::BatchResult] The result of an answer with a result for each recipient.
    # @raise [EmailError] PostHog refused the request, or answered without a result for each recipient.
    def answer((status, payload, retry_after))
      fields = payload.is_a?(Hash) ? payload : {}
      raise response_error(fields, status, retry_after) unless status.between?(200, 299)

      @warnings = @parse_warnings.call(fields['warnings']).uniq
      slots = fields['results']
      unless slots.is_a?(Array) && slots.size == @members.size
        raise EmailError.new(code: 'api_error', status_code: status, fix: RESEND_FIX,
                             message: 'PostHog answered the batch without a result for each recipient.')
      end

      results = @members.zip(slots).map { |member, slot| settle(member, slot.is_a?(Hash) ? slot : {}) }
      Emails::BatchResult.new(results: results.freeze, warnings: @warnings.dup.freeze)
    end

    # Remembers an attempt that failed, so a later attempt's refusal can't confirm what this one may have queued.
    def attempt_failed(error)
      @attempt_error = error
      return unless maybe_queued?(error)

      @maybe_queued = true
      @first_cause = error if @first_cause.nil?
    end

    # Every recipient of a request that failed as a whole is `unconfirmed` when any attempt may have queued it, and
    # `failed` otherwise.
    def failure(error)
      if @maybe_queued
        # PostHog's detail and why speak for one attempt, and can say nothing was sent or advise new keys. Each
        # recipient keeps the first attempt that may have queued it as its cause.
        send_each = unavailable?(error)
        recipient_error = restate(@first_cause, unconfirmed_message(@first_cause.code),
                                  send_each ? send_each_again(error, 'it', 'it goes out') : RESEND_FIX, nil)
        fix = send_each ? send_each_again(error, 'each recipient', 'each email goes out') : BATCH_RESEND_FIX
        error = restate(error, earlier_message(error), fix, nil)
      end
      status = @maybe_queued ? 'unconfirmed' : 'failed'
      results = @members.map { |member| result(member, status, error: recipient_error || error) }
      EmailBatchError.new(error, results: results.freeze, warnings: @warnings.dup.freeze)
    end

    private

    # The status, not the code, says whether PostHog may have queued the emails: a 4xx refused them, except a 409 for
    # keys still in flight. No answer, a 5xx and a 2xx without a result for each recipient leave them unknown.
    def maybe_queued?(error)
      status = error.status_code.to_i
      return true unless status.between?(400, 499)

      # PostHog's only other 409 is batch_unavailable, so a 409 whose body didn't name it may hold keys in flight.
      status == 409 && error.code != 'batch_unavailable'
    end

    def settle(member, slot)
      message_id = text(slot['message_id'])
      if slot['error'].nil? && slot['status'] == 'queued' && message_id
        return result(member, 'queued', message_id: message_id, replayed: slot['replayed'] == true)
      end

      answer = slot_error(slot['error'], message_id)
      if UNCONFIRMED_CODES.include?(answer.code)
        return result(member, 'unconfirmed', message_id: message_id, error: answer)
      elsif @maybe_queued && answer.code != 'idempotency_key_reused'
        # A refusal can't confirm an email that an earlier attempt of the request may have queued. The same key can't
        # succeed after a key conflict, so only that refusal fails the recipient.
        message = "PostHog didn't confirm this email (#{@first_cause.code}): it refused a retry with #{answer.code}, " \
                  'but an earlier attempt of this batch may have queued it, so it may still go out.'
        error = restate(@first_cause, message, RESEND_FIX, nil)
        return result(member, 'unconfirmed', message_id: message_id, error: error)
      end

      result(member, 'failed', message_id: message_id, error: answer)
    end

    def result(member, status, **fields)
      identity = { index: member.index, to: member.to, idempotency_key: member.idempotency_key, status: status }
      Emails::BatchEmailResult.new(**RESULT_DEFAULTS, **identity, **fields)
    end

    # PostHog's text speaks for the last attempt only: it can say nothing was sent, or advise a split or new keys, while
    # an earlier attempt may have queued every email. A caller who follows it without the keys sends a second email.
    def earlier_message(error)
      # The client raises client_closed itself, without a request.
      return EARLIER_CLOSED unless @attempt_error.equal?(error)

      format(maybe_queued?(error) ? UNCONFIRMED_BATCH : EARLIER_REFUSED, error.code)
    end

    # A refusal that says batch sends aren't available, after which another batch would be refused too.
    def unavailable?(error)
      return false unless @attempt_error.equal?(error)

      error.code == 'batch_unavailable' || (error.status_code == 404 && error.code == 'not_found' && error.field.nil?)
    end

    def send_each_again(error, whom, outcome)
      how = "end #{whom} again on its own with emails.send, not another batch, with the same idempotency_key within " \
            "24 hours of the first request that used it, so #{outcome} once, and #{email}."
      return "S#{how}" unless @template_form && error.status_code == 404

      "Check template_id first: the template may be gone. If it's right, s#{how}"
    end

    def email
      @template_form ? TEMPLATE_EMAIL : CODE_EMAIL
    end

    def unconfirmed_message(code)
      "PostHog didn't confirm this email (#{code}), so it may still go out."
    end

    def restate(error, message, fix, why)
      EmailError.new(code: error.code, message: message, status_code: error.status_code, why: why, fix: fix,
                     docs_url: error.docs_url, field: error.field, retry_after: error.retry_after,
                     message_id: error.message_id)
    end

    def response_error(fields, status, retry_after)
      answered = fields.compact
      fields = if status == 404 && unnamed_not_found?(answered)
                 # An unknown template, batch sends that are off and a server without the route answer alike, and
                 # after launch a wrong template ID is the likely one.
                 @template_form ? NO_TEMPLATE : NO_CODE_BATCH
               elsif status == 413
                 too_large(answered)
               else
                 answered
               end
      if fields['code'] == 'batch_unavailable'
        fields = fields.merge('detail' => UNAVAILABLE_DETAIL,
                              'fix' => 'Until batch sends are available, send each recipient on its own with ' \
                                       "emails.send, with its idempotency_key and #{email}: the email the batch " \
                                       'would have sent.')
      end
      @reply_error.call(fields, status, retry_after)
    end

    def unnamed_not_found?(answered)
      %w[not_found api_error].include?(text(answered['code']) || 'api_error') && text(answered['attr']).nil?
    end

    def too_large(answered)
      fields = TOO_LARGE.merge(answered.select { |_, value| text(value) })
      # One recipient can't be split, so only a smaller email gets through, whatever the reply advises.
      @members.size > 1 ? fields : fields.merge('fix' => SMALLER_FIX)
    end

    def slot_error(error, message_id)
      unless error.is_a?(Hash)
        return EmailError.new(code: 'api_error', message_id: message_id, fix: RESEND_FIX,
                              message: "PostHog didn't confirm this email: its answer had no readable result for it, " \
                                       'so it may still go out.')
      end

      code = text(error['code']) || 'api_error'
      status = error['status'].is_a?(Integer) ? error['status'] : nil
      return key_conflict(status, message_id) if code == 'idempotency_key_reused'

      # EmailError#message_id means PostHog may have accepted the email, so a refusal leaves it on the result only.
      unconfirmed = UNCONFIRMED_CODES.include?(code)
      # PostHog's detail for these codes can read as a refusal or advise a retry, while the email may still go out.
      message = if unconfirmed
                  unconfirmed_message(code)
                else
                  text(error['detail']) || "PostHog didn't queue this email: #{code}."
                end
      EmailError.new(code: code, status_code: status, message_id: (message_id if unconfirmed),
                     fix: (RESEND_FIX if unconfirmed), message: message)
    end

    # PostHog names the email it keeps for the key, which can be another request's, so the ID is never this email's.
    def key_conflict(status, message_id)
      message = 'PostHog refused this email with idempotency_key_reused: an earlier request used its idempotency_key.'
      message += " Message ID #{message_id} belongs to that earlier request, not to this email." if message_id
      EmailError.new(code: 'idempotency_key_reused', status_code: status, message: message, fix: KEY_CONFLICT_FIX)
    end

    # A blank string, or one that isn't valid UTF-8, names nothing.
    def text(value)
      value if value.is_a?(String) && value.valid_encoding? && !value.strip.empty?
    end
  end
end
