# frozen_string_literal: true

module Realuptime
  module Errors
    # PII scrub-by-default, client-side (the internal-docs repo's errors-plan.md, "PII
    # scrub-by-default, specified"). A byte-for-byte port of
    # errors-js/scrub.ts and errors-py/realuptime_errors.py's
    # scrub half; the shared vectors (scrub-vectors.json, vendored into this
    # gem and asserted byte-identical to errors-js/scrub-vectors.json
    # by test/vendored_vectors_test.rb) pin all four implementations -- JS,
    # Python, this one, and the server's second net -- to identical output.
    #
    # The pattern rules, in the shared order. The secrets of well-known
    # services (SECRET_TOKENS, SECRET_ADDRESSES) go before them, whole, so that
    # no general rule cuts one:
    #   1. JWT three-dot shape
    #   2. prefixed keys (sk_/pk_/rk_/ghp_/gho_/ghs_/xox?_/rua_/rue_/ru_live_)
    #   3. card-shaped digit runs, 13-19 digits, Luhn-checked
    #   4. long hex runs (32+)
    #   5. long base64-ish runs (40+)
    #   6. values named as a credential
    #
    # REMOVAL (value replaced whole) unless allow-listed by name:
    #   - headers authorization / proxy-authorization / cookie / set-cookie
    #   - identity (wire v2): user.email and user.username. user.id is NOT
    #     removed; an opaque id in the customer's own key space is not
    #     contact data, and it is what makes "how many users hit this"
    #     answerable.
    module Scrub
      SCRUBBED = "[scrubbed]"

      REMOVED_HEADERS = %w[authorization proxy-authorization cookie set-cookie].freeze
      REMOVED_USER_FIELDS = %w[user.email user.username].freeze

      JWT_RE = /(?a:\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b)/.freeze
      PREFIXED_KEY_RE = /(?a:\b(?:sk|pk|rk|ghp|gho|ghs|xox[a-z]|rua|rue|ru_live|whsec)_[A-Za-z0-9_-]{8,})/.freeze
      AWS_KEY_RE = /(?a:\b(?:AKIA|ASIA)[0-9A-Z]{16}\b)/.freeze
      CARD_RE = /(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)/.freeze
      HEX_RE = /(?a:\b[0-9a-fA-F]{32,}\b)/.freeze
      BASE64_RE = /(?<![A-Za-z0-9+_=-])[A-Za-z0-9+_-]{40,}={0,2}/.freeze
      URL_CREDS_RE = %r{(?a:\b)([a-zA-Z][a-zA-Z0-9+.-]{0,31})://[^\s/@:]*:[^\s/@]+@}.freeze

      # The secrets known by their shape: secretFormats in scrub-vectors.json,
      # which names each one and is compared with these lists by the tests.
      # Change it there and in all five SDKs together.
      SECRET_BEFORE = '(^|[^A-Za-z0-9]|\\\\(?:[nrt]|u[0-9A-Fa-f]{4})|%(?:25)*[0-7][0-9A-Fa-f]|\\[[0-9;]{1,16}m)'
      SECRET_AFTER = '[A-Za-z0-9+_-]*'
      SECRET_TOKENS = [
        'gh[pousr]_[A-Za-z0-9_-]{16,}(?:\\.[A-Za-z0-9_-]{16,}){0,2}|github_pat_[A-Za-z0-9_]{20,}',
        'gl(?:pat|dt|rt|rtr|cbt|ptt|ft|imt|agent|oas|soat|ffct|wt)-[A-Za-z0-9_-]{16,}(?:\\.[A-Za-z0-9_-]{2,}){0,2}|GR1348941[A-Za-z0-9_-]{16,}',
        'xox[a-z](?:\\.xox[a-z])?-(?:[A-Za-z0-9-]|\\[scrubbed\\]){6,}|x(?:app|wfp)-[0-9]-(?:[A-Za-z0-9-]|\\[scrubbed\\]){6,}',
        '(?:bot)?[0-9]{8,12}(?::|%(?:25)*3[Aa])AA[A-Za-z0-9_-]{20,}',
        '(?:[MNO][DTjz][AEIMQUYcgk][0-5w-z]){5,}[A-Za-z0-9]{0,4}\\.[A-Za-z0-9_-]{6}\\.[A-Za-z0-9_-]{20,}',
        'AIza[A-Za-z0-9_-]{30,}|AQ\\.A[A-Za-z0-9_-]{20,}|ya29\\.[A-Za-z0-9_-]{20,}|GOCSPX-[A-Za-z0-9_-]{20,}|1//0[A-Za-z0-9_-]{20,}',
        'sk-(?:ant|proj|svcacct|admin|None|or|lf)-[A-Za-z0-9_-]{16,}|sk-[A-Za-z0-9]{20,}',
        '(?:hf|r8|gsk)_[A-Za-z0-9]{30,}|(?:pplx|xai|csk)-[A-Za-z0-9]{30,}|(?:nvapi|tvly)-[A-Za-z0-9_-]{24,}|lsv2_(?:pt|sk)_[A-Za-z0-9_]{24,}|pcsk_[A-Za-z0-9_]{24,}',
        '[spr]k_(?:live|test|prod|org)_[A-Za-z0-9_-]{8,}|(?:sub_)?whsec_[A-Za-z0-9_+/=-]{8,}',
        'ru_(?:live|staff|client|ev|wb|scim)_[a-z_-]{0,60}[A-Z0-9][A-Za-z0-9_-]{7,}|ru[ae]_[0-9a-f]{8,}|hb_[a-z_-]{0,60}[A-Z0-9][A-Za-z0-9_-]{7,}',
        '(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{16}\\b|ABSK[A-Za-z0-9+/]{30,}={0,2}|bedrock-api-key-[A-Za-z0-9+/=_-]{16,}',
        '[A-Za-z0-9_~.]{3}[0-9]Q~[A-Za-z0-9_~.-]{30,}',
        'cf(?:k|ut|at|oat|ast)_[A-Za-z0-9_-]{30,}|do[oprs]_v1_[0-9a-f]{30,}|fo1_[A-Za-z0-9_-]{30,}|fm[12][ar]?_(?:[A-Za-z0-9+/=]|\\[scrubbed\\]){20,}|HRKU-[A-Za-z0-9_-]{30,}|nf[a-z]_[A-Za-z0-9]{30,}|vc[a-z]_[A-Za-z0-9]{24,}|vercel_blob_rw_[A-Za-z0-9_]{20,}',
        'sbp_[0-9a-f]{30,}|sb_secret_[A-Za-z0-9_-]{20,}|pscale_(?:tkn|pw|oauth)_[A-Za-z0-9_=.-]{20,}|dapi[0-9a-f]{32}',
        'shp[a-z]{2}_[A-Za-z0-9]{24,}|sq0[a-z]{3}-[A-Za-z0-9_-]{20,}|EAA[A-Za-z0-9_-]{40,}',
        'SG\\.[A-Za-z0-9_-]{16,}\\.[A-Za-z0-9_-]{16,}|re_[A-Za-z0-9]{8}_[A-Za-z0-9]{20,}|x(?:keysib|smtpsib)-[A-Za-z0-9-]{20,}|key-[0-9a-f]{32}',
        'npm_[A-Za-z0-9]{30,}|pypi-AgE[A-Za-z0-9_-]{16,}|rubygems_[0-9a-f]{40,}|cio[A-Za-z0-9]{32}|oy2[a-z0-9]{43}|dckr_[a-z]{3}_[A-Za-z0-9_-]{20,}',
        'lin_(?:api|oauth)_[A-Za-z0-9]{30,}|ntn_[A-Za-z0-9]{30,}|secret_[A-Za-z0-9]{40,}|AT(?:ATT|CTT)3[A-Za-z0-9_=-]{20,}|PMAK-[0-9a-f]{20,}-[0-9a-f]{20,}|NR(?:AK|II|AA|RA|BR)-[A-Za-z0-9_-]{20,}|sntry[a-z]_[A-Za-z0-9_+/=.-]{20,}|gl(?:sa|c)_[A-Za-z0-9_+/=]{30,}|hv[sbr]\\.[A-Za-z0-9_-]{20,}|dt0[a-z][0-9]{2}\\.[A-Za-z0-9]{20,}\\.[A-Za-z0-9]{20,}|pul-[0-9a-f]{40}|ops_eyJ[A-Za-z0-9+/=_-]{20,}|access-(?:sandbox|development|production)-[0-9a-f-]{20,}|FLWSECK(?:_TEST)?-[A-Za-z0-9-]{12,}|oauth:[a-z0-9]{30}',
        'eyJ[A-Za-z0-9]{4,}\\.(?:eyJ[A-Za-z0-9_-]{4,}(?:\\.[A-Za-z0-9_-]+)?|[A-Za-z0-9_-]*(?:\\.[A-Za-z0-9_-]{4,}){1,3})',
        '-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----(?:[^-]*(?:-[^-]+)*-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----|(?:[ \\t\\r\\n]|\\\\[nr])+(?:[A-Za-z0-9+/]{20,}|\\[scrubbed\\])(?:[A-Za-z0-9+/= \\t\\r\\n\\\\]|\\[scrubbed\\])*)',
      ].freeze
      SECRET_ADDRESSES = [
        '(hooks\\.slack\\.com(?:/|\\\\/|%(?:25)*2[Ff])(?:services|workflows|triggers)(?:/|\\\\/|%(?:25)*2[Ff]))(?:[A-Za-z0-9_+/=~-]|[.@:][A-Za-z0-9]|%(?:25)*(?:2[BbFf]|3[AaDd]|40)|\\\\/|\\[scrubbed\\]){8,}',
        '(discord(?:app)?\\.com/api/(?:v[0-9]{1,2}/)?webhooks/(?:[0-9]{5,20}|\\[scrubbed\\])/)[A-Za-z0-9_+-]{8,}',
        '(webhook\\.office\\.com/webhookb2/)(?:[A-Za-z0-9_+/=~-]|[.@:][A-Za-z0-9]|%(?:25)*(?:2[BbFf]|3[AaDd]|40)|\\\\/|\\[scrubbed\\]){8,}',
        '(hooks\\.zapier\\.com/hooks/(?:catch|standard)/|hook\\.[a-z0-9.]{2,12}\\.make\\.com/|maker\\.ifttt\\.com/[a-z/_0-9A-Z-]{1,80}/key/)(?:[A-Za-z0-9_+/=~-]|[.@:][A-Za-z0-9]|%(?:25)*(?:2[BbFf]|3[AaDd]|40)|\\\\/|\\[scrubbed\\]){8,}',
        '(AccountKey=)(?:[A-Za-z0-9_+/=~-]|[.@:][A-Za-z0-9]|%(?:25)*(?:2[BbFf]|3[AaDd]|40)|\\\\/|\\[scrubbed\\]){20,}',
        '([Bb]earer(?:[ +]|%20))(?:[A-Za-z0-9_+/=~-]|[.@:][A-Za-z0-9]|%(?:25)*(?:2[BbFf]|3[AaDd]|40)|\\\\/|\\[scrubbed\\]){20,}',
      ].freeze
      TOKEN_RE = Regexp.new("(?a:#{SECRET_BEFORE.sub('^', '\A')}(?:#{SECRET_TOKENS.join('|')})#{SECRET_AFTER})").freeze
      ADDRESS_RE = Regexp.new("(?a:#{SECRET_ADDRESSES.join('|')})").freeze
      ADDRESS_HINTS = [".com", "AccountKey=", "earer"].freeze
      KEEP_BEFORE = "\\1#{SCRUBBED}"
      KEEP_ADDRESS = "#{SECRET_ADDRESSES.each_index.map { |i| "\\#{i + 1}" }.join}#{SCRUBBED}"

      # Key-name denylist (REA-474): see errors-js/scrub.ts's module
      # doc for the full rationale. Matched against whole camelCase/
      # snake_case segments (and contiguous joins of them) so "tokenizer"
      # and "authentic" never match "token" / "auth".
      KEY_DENYLIST = %w[
        password passwd secret token apikey auth authorization
        credential credentials privatekey accesskey session
        pw pwd passphrase sig signature sid otp
      ].freeze

      # The named-value rule: see scrubNamed in errors-js/scrub.ts, whose steps
      # and order this follows. It works on bytes, so positions stay cheap on
      # text that is not ASCII; UNICODE_SPACE_RE is JavaScript's \s in UTF-8.
      WEAK_NAMES = %w[auth session sig signature sid].freeze
      ERROR_TAILS = %w[error errors exception].freeze
      MESSAGE_TAILS = %w[
        error errors exception exceptions warning failure failures failed expired invalid
        missing required rejected denied revoked mismatch malformed unauthorized unsupported unknown disabled found
      ].freeze
      PROSE_WORDS = %w[
        null none nil undefined true false nan string number boolean bool str int bytes any object
        expired invalid missing required empty blank malformed revoked rejected denied failed incorrect wrong
        mismatch unexpected unauthorized unsupported unknown disabled optional not no is are was has have must
        should cannot can could may the a an
      ].freeze
      SCHEMES = %w[bearer basic negotiate ntlm token apikey jwt dpop].freeze
      PARAM_SCHEMES = %w[digest hawk oauth signature aws4-hmac-sha256].freeze
      PAIR_HEAD_RE = /([A-Za-z0-9_.\[\]-]{1,64})(?![A-Za-z0-9_.\[\]-])(\\{0,7}["'`])?([ \t]{0,32})(=>|:=|={1,3}|:)([ \t]{0,32})/n.freeze
      QUOTE_OPEN_RE = /\G(?:[bBuUrRfFnN]|[bB][rR]|[rR][bB]|(\\{1,7}))?["'`]/n.freeze
      SCHEME_RE = /\G([A-Za-z0-9-]{1,20})[ \t]{1,32}/n.freeze
      PORT_RE = /\G[0-9]{1,5}(?:[^A-Za-z0-9]|\z)/n.freeze
      PROSE_RE = /\G([A-Za-z0-9_]{1,16})[.!?:)\]}]{0,8}(?=[\x00- \\&#;,"'<>]|\z)/n.freeze
      WEAK_RE = /\G[!$%()*+\-.\/0-9:=?@A-Z\[\\\]^_`a-z{|}~\x7f]{0,64}/n.freeze
      LINE_RE = /\G[^\r\n]*/n.freeze
      UNICODE_SPACE_RE = /\G(?:\xC2\xA0|\xE1\x9A\x80|\xE2\x80[\x80-\x8A\xA8\xA9\xAF]|\xE2\x81\x9F|\xE3\x80\x80|\xEF\xBB\xBF)/n.freeze

      module_function

      def key_segments(key)
        spaced = key.to_s.gsub(/([a-z0-9])([A-Z])/, '\1_\2')
        spaced.split(/[^a-zA-Z0-9]+/).reject(&:empty?).map(&:downcase)
      end

      def key_denylisted?(key)
        segments_denylisted?(key_segments(key))
      end

      def segments_denylisted?(segments)
        segments.each_index do |i|
          joined = +""
          (i...segments.length).each do |j|
            joined << segments[j]
            return true if KEY_DENYLIST.include?(joined)
          end
        end
        false
      end

      def luhn_valid?(digits)
        total = 0
        double = false
        digits.reverse.each_char do |ch|
          d = ch.ord - 48
          if double
            d *= 2
            d -= 9 if d > 9
          end
          total += d
          double = !double
        end
        (total % 10).zero?
      end

      # The pattern rules over one string, in the shared order. Pure.
      def scrub_string(value)
        out = value.gsub(URL_CREDS_RE) { "#{Regexp.last_match(1)}://#{SCRUBBED}@" }
        out = out.gsub(TOKEN_RE, KEEP_BEFORE)
        out = out.gsub(ADDRESS_RE, KEEP_ADDRESS) if ADDRESS_HINTS.any? { |hint| out.include?(hint) }
        out = out.gsub(JWT_RE, SCRUBBED)
        out = out.gsub(PREFIXED_KEY_RE, SCRUBBED)
        out = out.gsub(AWS_KEY_RE, SCRUBBED)
        out = out.gsub(CARD_RE) do |run|
          digits = run.delete(" -")
          digits.length >= 13 && digits.length <= 19 && luhn_valid?(digits) ? SCRUBBED : run
        end
        out = out.gsub(HEX_RE, SCRUBBED)
        out = out.gsub(BASE64_RE, SCRUBBED)
        scrub_named(out)
      end

      def scrub_named(text)
        s = text.b
        out = "".b
        last = 0
        pos = 0
        while (m = PAIR_HEAD_RE.match(s, pos))
          pos = m.end(4)
          span = named_value(s, m, last)
          next if span.nil?

          from, to, pos = span
          next unless to > from

          out << s.byteslice(last, from - last) << SCRUBBED
          last = to
        end
        return text if last.zero?

        (out << s.byteslice(last, s.bytesize - last)).force_encoding(text.encoding)
      end

      # The value to replace and where to go on, or nil when it is no pair.
      def named_value(s, m, last)
        start = m.begin(1)
        value = m.end(0)
        name = m[1]
        sep = m[4]
        colon = sep == ":"
        segments = key_segments(name)
        if [%w[key], %w[id]].include?(segments)
          # "API key: x", "Session ID: x": the word before belongs to the name.
          from = [last, start - 17].max
          word = s.byteslice(from, start - from)[/([A-Za-z]{1,16}) \z/n, 1]
          segments.unshift(word.downcase) if word
        end
        return nil unless segments_denylisted?(segments)

        if (open = QUOTE_OPEN_RE.match(s, value))
          return nil if colon && m[2].nil? && ERROR_TAILS.include?(segments.last)

          from = open.end(0)
          to, following = quoted_end(s, from, s.bytesize, open[1].to_s.bytesize, s.getbyte(from - 1))
          return [from, to, following]
        end

        weak = false
        if colon
          if m[2].nil?
            spaced = !m[3].empty? || !m[5].empty?
            return nil if s.getbyte(value) == 58 || (!spaced && s.byteslice(value, 2) == "//")

            return nil if MESSAGE_TAILS.include?(segments.last)

            weak, whole = credential_in(segments)
            return nil if !whole && !spaced && name.match?(/[.-]/n) && PORT_RE.match?(s, value)
          end
        elsif sep == "=>"
          return nil if m[2].nil? && name[0] != "[" && (start.zero? || s.getbyte(start - 1) != 58)
        elsif !m[3].empty? || !m[5].empty?
          return nil
        end
        to = bare_value_end(s, start, value, !m[2].nil?, colon || sep == "=>", weak, segments.last == "authorization")
        to > value ? [value, to, to] : nil
      end

      # Weak: only everyday words mark this name. Last: its last segment does.
      def credential_in(segments)
        weak = true
        last = false
        segments.each_index do |i|
          joined = +""
          (i...segments.length).each do |j|
            joined << segments[j]
            next unless KEY_DENYLIST.include?(joined)

            weak &&= WEAK_NAMES.include?(joined)
            last ||= j == segments.length - 1
          end
        end
        [weak, last]
      end

      def word_byte?(byte)
        !byte.nil? && (byte.between?(48, 57) || byte.between?(65, 90) || byte.between?(97, 122) || byte == 95)
      end

      def quoted_end(s, index, size, slashes, quote)
        run = 0
        while index < size
          byte = s.getbyte(index)
          if byte == 92
            run += 1
            index += 1
            next
          end
          if byte == quote
            return [index - run, index - run] if run < slashes

            following = index + 1 < size ? s.getbyte(index + 1) : nil
            if run % (2 * slashes + 2) == slashes && !word_byte?(following)
              return [index - slashes, index + 1] if slashes != 0 || following != quote

              index += 1
            end
          end
          run = 0
          index += 1
        end
        [size, size]
      end

      def group_end(s, index)
        depth = 0
        run = 0
        size = s.bytesize
        while index < size
          byte = s.getbyte(index)
          case byte
          when 92
            run += 1
            index += 1
            next
          when 40, 91, 123
            depth += 1
          when 41, 93, 125
            depth -= 1
            return index + 1 if depth.zero?
          when 34, 39, 96
            index = quoted_end(s, index + 1, size, run, byte)[1]
            run = 0
            next
          end
          run = 0
          index += 1
        end
        size
      end

      def bare_end(s, index, trim)
        core = index
        size = s.bytesize
        while index < size
          byte = s.getbyte(index)
          case byte
          when 34, 35, 38, 39, 44, 59, 60, 62, 9..13, 32
            return core
          when 40, 91, 123
            index = group_end(s, index)
          when 41, 93, 125, 92
            index += 1
            next if trim
          else
            return core if byte >= 128 && UNICODE_SPACE_RE.match?(s, index)

            index += 1
          end
          core = index
        end
        core
      end

      def prose_at?(s, index)
        m = PROSE_RE.match(s, index)
        !m.nil? && PROSE_WORDS.include?(m[1].downcase)
      end

      def weak_at?(s, index)
        return true if s.byteslice(index, SCRUBBED.bytesize) == SCRUBBED

        value = WEAK_RE.match(s, index)[0]
        value.bytesize >= 6 && value.match?(/[0-9+=]/n) && !value.match?(PORT_RE)
      end

      # The end of an Authorization value: its line, or the quotes around it.
      def line_end(s, start, value, quoted)
        size = LINE_RE.match(s, value).end(0)
        before = start.positive? && !quoted ? s.getbyte(start - 1) : nil
        if [34, 39, 96].include?(before)
          slashes = 0
          slashes += 1 while slashes < 7 && start - 2 - slashes >= 0 && s.getbyte(start - 2 - slashes) == 92
          return quoted_end(s, value, size, slashes, before)[0]
        end
        run = 0
        index = value
        while index < size
          byte = s.getbyte(index)
          case byte
          when 92
            run += 1
            index += 1
            next
          when 34, 39, 96
            at = index - run
            opens = [32, 9, 44, 40, 61].include?(s.getbyte(at - 1)) && s.byteslice(at - 2, 2) != "=="
            return at if at > value && !opens

            index = quoted_end(s, index + 1, size, run, byte)[1]
            run = 0
            next
          end
          run = 0
          index += 1
        end
        size
      end

      def token_end(s, index, colon)
        finish = bare_end(s, index, colon)
        return finish unless finish == index || s.getbyte(finish - 1) == 61

        open = QUOTE_OPEN_RE.match(s, finish)
        return finish if open.nil?

        from = open.end(0)
        quoted_end(s, from, s.bytesize, open[1].to_s.bytesize, s.getbyte(from - 1))[1]
      end

      def bare_value_end(s, start, index, quoted, colon, weak, authorization)
        return index if colon && prose_at?(s, index)

        m = SCHEME_RE.match(s, index)
        scheme = m && m.end(0) < s.bytesize ? m[1].downcase : ""
        if SCHEMES.include?(scheme) || PARAM_SCHEMES.include?(scheme)
          at = m.end(0)
          return index if colon && prose_at?(s, at)
          return line_end(s, start, index, quoted) if authorization || PARAM_SCHEMES.include?(scheme)

          finish = token_end(s, at, colon)
          return finish if finish > at
        end
        return line_end(s, start, index, quoted) if authorization && colon
        return index if weak && !weak_at?(s, index)

        bare_end(s, index, colon)
      end

      # A flat string map (tags, custom context, device, frame locals): a
      # key denylisted by name (REA-474) replaces the value whole,
      # regardless of shape; otherwise the value passes the pattern rules.
      # Keys themselves are always left alone.
      def scrub_string_map(value)
        return value unless value.is_a?(Hash)

        value.each_with_object({}) do |(name, entry), out|
          out[name] = if !entry.is_a?(String)
                        entry
                      elsif key_denylisted?(name)
                        SCRUBBED
                      else
                        scrub_string(entry)
                      end
        end
      end

      def scrub_breadcrumb(crumb)
        return crumb unless crumb.is_a?(Hash)

        out = crumb.dup
        out["message"] = scrub_string(out["message"]) if out["message"].is_a?(String)
        out["data"] = scrub_string_map(out["data"]) if out["data"].is_a?(Hash)
        out
      end

      def scrub_user(user, allowed)
        return user unless user.is_a?(Hash)

        out = user.dup
        out["id"] = scrub_string(out["id"]) if out["id"].is_a?(String)
        REMOVED_USER_FIELDS.each do |field|
          key = field.sub("user.", "")
          value = out[key]
          next unless value.is_a?(String)

          out[key] = allowed.include?(field) ? scrub_string(value) : SCRUBBED
        end
        out
      end

      def scrub_frame(frame)
        return frame unless frame.is_a?(Hash)
        return frame unless frame["contextLine"] || frame["preContext"] || frame["postContext"] || frame["vars"]

        out = frame.dup
        out["contextLine"] = scrub_string(out["contextLine"]) if out["contextLine"].is_a?(String)
        %w[preContext postContext].each do |key|
          lines = out[key]
          out[key] = lines.map { |line| line.is_a?(String) ? scrub_string(line) : line } if lines.is_a?(Array)
        end
        out["vars"] = scrub_string_map(out["vars"]) if out["vars"].is_a?(Hash)
        out
      end

      # Scrubs one wire event (string-keyed Hash). Returns a new Hash; never
      # mutates the input.
      def scrub_event(event, allow_fields = nil)
        allowed = (allow_fields || []).map { |f| f.to_s.downcase }
        out = event.dup
        out["message"] = scrub_string(out["message"]) if out["message"].is_a?(String)
        out["breadcrumbs"] = out["breadcrumbs"].map { |c| scrub_breadcrumb(c) } if out["breadcrumbs"].is_a?(Array)
        out["frames"] = out["frames"].map { |f| scrub_frame(f) } if out["frames"].is_a?(Array)
        %w[tags context device].each do |key|
          out[key] = scrub_string_map(out[key]) if out[key].is_a?(Hash)
        end
        out["user"] = scrub_user(out["user"], allowed) if out["user"].is_a?(Hash)
        request = out["request"]
        if request.is_a?(Hash)
          request = request.dup
          request["path"] = scrub_string(request["path"]) if request["path"].is_a?(String)
          request["route"] = scrub_string(request["route"]) if request["route"].is_a?(String)
          headers = request["headers"]
          if headers.is_a?(Hash)
            request["headers"] = headers.each_with_object({}) do |(name, value), scrubbed|
              lower = name.to_s.downcase
              scrubbed[name] = if (REMOVED_HEADERS.include?(lower) || key_denylisted?(lower)) && !allowed.include?(lower)
                                 SCRUBBED
                               else
                                 value.is_a?(String) ? scrub_string(value) : value
                               end
            end
          end
          out["request"] = request
        end
        out
      end
    end
  end
end
