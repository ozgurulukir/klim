# frozen_string_literal: true

require "cgi"
require "kramdown"
require "kramdown-parser-gfm"

module AuditManager
  # Renders Markdown to safe HTML (headings, tables, lists, code blocks).
  #
  # Kramdown deliberately passes raw HTML/IAL attributes through unchanged,
  # so the parsed tree is rewritten before conversion: raw/comment nodes
  # become inert text, HTML elements are unwrapped to their text children,
  # and only a small allowlist of attributes and URL schemes survives.
  module MarkdownRenderer
    ALLOWED_URL_SCHEMES = %w[http https mailto].freeze
    # Named HTML5 entities that can hide a scheme separator or whitespace.
    # CGI.unescapeHTML decodes numeric entities but not these named ones.
    NAMED_URL_ENTITIES = {
      "colon" => ":",
      "tab" => "\t",
      "newline" => "\n",
      "sol" => "/",
      "bsol" => "\\"
    }.freeze
    NAMED_URL_ENTITY_PATTERN = /&(colon|tab|newline|sol|bsol);/i
    COMMON_ATTRS = %w[id class title].freeze
    URL_ATTRS = %w[href src cite].freeze
    SAFE_CLASS_TOKENS = %w[
      footnotes footnote reversefootnote
      highlight
      task-list task-list-item task-list-item-checkbox
    ].freeze
    LANGUAGE_CLASS_PATTERN = /\Alanguage-[A-Za-z0-9_+-]+\z/
    USER_ID_PREFIX = "user-content-"
    ALLOWED_ATTRS = {
      a: %w[href].freeze,
      img: %w[src alt width height].freeze,
      td: %w[align].freeze,
      th: %w[align].freeze,
      ol: %w[start].freeze,
      input: %w[type checked disabled].freeze,
      blockquote: %w[cite].freeze
    }.freeze
    # Inline {::options} can override converter options (math_engine,
    # footnote_prefix, footnote_link_text, ...) and unlock raw HTML fallbacks.
    FORBIDDEN_INLINE_OPTIONS = Kramdown::Options.definitions.keys.freeze
    # IAL :refs that only trigger safe structural features in Kramdown's HTML
    # converter (TOC, footnote placement, standalone images). `auto_ids-*`
    # refs are excluded because convert_dt emits them as unprefixed IDs.
    SAFE_IAL_REF_PATTERN = /\A(?:toc|footnotes|standalone)\z/
    # Kramdown's abbreviation converter emits el.value as raw HTML.
    UNSAFE_ABBREV_VALUE = /[<>&"'\u0000-\u001F\u007F]/

    # Kramdown's HTML converter interpolates a standalone image's alt text into
    # <figcaption> *unescaped* (only the `<img alt="...">` attribute is escaped
    # by html_attributes), so `![<img src=x onerror=...>](u.png){: standalone}`
    # would emit live markup. Overriding just the figcaption text keeps the
    # attribute path untouched, which avoids double-escaping the alt attribute.
    class EscapedFigcaptionHtmlConverter < Kramdown::Converter::Html
      def initialize(root, options)
        super
        @rendered_abbrev_ids = {}
      end

      # The parser shares one abbreviation attribute hash across every use, so
      # emitting its id on each <abbr> would duplicate the id. Keep it on the
      # first use only; later uses still carry the title and class.
      def convert_abbreviation(el, _indent)
        attrs = @root.options[:abbrev_attr][el.value].dup
        if attrs.key?("id")
          id = attrs["id"]
          if @rendered_abbrev_ids.key?(id)
            attrs.delete("id")
          else
            @rendered_abbrev_ids[id] = true
          end
        end
        title = @root.options[:abbrev_defs][el.value]
        attrs["title"] = title unless title.empty?
        format_as_span_html("abbr", attrs, el.value)
      end

      def convert_standalone_image(el, indent)
        figure_attr = el.attr.dup
        image_attr = el.children.first.attr.dup

        if image_attr.key?("class") && !figure_attr.key?("class")
          figure_attr["class"] = image_attr.delete("class")
        end
        if image_attr.key?("id") && !figure_attr.key?("id")
          figure_attr["id"] = image_attr.delete("id")
        end

        # CGI.escapeHTML (unlike Kramdown's escape_html(:text)) also escapes the
        # '&' of entity references, so `&#60;b&#62;` cannot reconstitute a tag.
        caption = CGI.escapeHTML(image_attr["alt"].to_s)
        indent_padding = " " * (indent + @indent)
        body = "#{indent_padding}<img#{html_attributes(image_attr)} />\n"
        body << "#{indent_padding}<figcaption>#{caption}</figcaption>\n"
        format_as_indented_block_html("figure", figure_attr, body, indent)
      end
    end

    module_function

    def render(markdown_text)
      source = markdown_text.to_s
      doc = Kramdown::Document.new(
        source,
        input: "GFM",
        hard_wrap: false,
        html_to_native: false,
        auto_ids: true,
        auto_id_prefix: USER_ID_PREFIX,
        forbidden_inline_options: FORBIDDEN_INLINE_OPTIONS.dup
      )

      sanitize_tree!(doc.root, {}.compare_by_identity)
      deduplicate_ids!(doc.root)
      rewrite_fragment_hrefs!(doc.root)
      # Render through the subclass that escapes the standalone-image
      # figcaption; `Document#to_html` cannot be told to use another converter.
      output, = EscapedFigcaptionHtmlConverter.convert(doc.root, doc.options)
      output
    rescue Kramdown::Error
      "<pre>#{CGI.escapeHTML(source.to_s)}</pre>\n"
    end

    def sanitize_tree!(element, seen = {}.compare_by_identity)
      return unless element.respond_to?(:children=)
      return if seen[element]

      seen[element] = true

      sanitized = []
      (element.children || []).each do |child|
        case child.type
        when :raw, :xml_comment, :xml_pi, :comment
          # Raw blocks/inline passthrough ({::nomarkdown}, comments) must
          # never emit markup; keep the text so content is not lost.
          sanitized << Kramdown::Element.new(:text, child.value.to_s)
        when :html_element
          if checkbox_input?(child)
            sanitize_attrs!(child)
            sanitize_tree!(child, seen)
            sanitized << child
          else
            # An HTML element is unwrapped to its children: its attributes
            # are dropped and its text survives (e.g. <b>bold</b> -> bold).
            sanitize_tree!(child, seen)
            sanitized.concat(child.children || [])
          end
        when :abbreviation
          # Only plain-text abbreviations can stay; unsafe values become
          # inert text nodes that Kramdown's HTML converter escapes.
          if child.value.to_s.match?(UNSAFE_ABBREV_VALUE)
            sanitized << Kramdown::Element.new(:text, child.value.to_s)
          else
            sanitize_attrs!(child)
            sanitize_tree!(child, seen)
            sanitized << child
          end
        else
          sanitize_attrs!(child)
          sanitize_tree!(child, seen)
          sanitized << child
        end
      end
      element.children = sanitized

      # Footnote references store their definition subtree in `value`, and
      # abbreviation IALs live in root options. The converter renders both
      # outside `children`, so they need sanitizing explicitly.
      sanitize_embedded_values!(element, seen)
    end
    private_class_method :sanitize_tree!

    # Walk Element-valued node values and options (footnote definitions,
    # abbreviation attributes, IAL payloads) that `sanitize_tree!` cannot
    # reach via `children`. A seen set guards against cyclic references.
    def sanitize_embedded_values!(element, seen)
      sanitize_tree_value!(element.value, seen)
      element.options.each_value do |value|
        attribute_hash = element.options[:abbrev_attr].is_a?(Hash) && element.options[:abbrev_attr].equal?(value)
        sanitize_tree_value!(value, seen, attribute_hash: attribute_hash)
      end
    end
    private_class_method :sanitize_embedded_values!

    def sanitize_tree_value!(value, seen, attribute_hash: false)
      case value
      when Kramdown::Element
        sanitize_attrs!(value) unless attribute_hash
        sanitize_tree!(value, seen)
      when Hash
        if attribute_hash
          value.delete_if { |_, entry| !sanitize_attr_hash!(entry, seen) }
        else
          value.each_value { |entry| sanitize_tree_value!(entry, seen) }
        end
      when Array
        value.each { |entry| sanitize_tree_value!(entry, seen) }
      end
    end
    private_class_method :sanitize_tree_value!

    # Abbreviation IAL values may be plain attribute hashes or Element
    # subtrees; both must satisfy the same attribute, class, id, and IAL rules.
    def sanitize_attr_hash!(raw, seen)
      return false unless raw.is_a?(Hash) || raw.is_a?(Kramdown::Element)

      allowed = COMMON_ATTRS + ALLOWED_ATTRS.fetch(:abbreviation, [])
      if raw.is_a?(Kramdown::Element)
        sanitize_ial!(raw)
        sanitize_attr_map!(raw.attr, allowed: allowed)
        sanitize_tree!(raw, seen)
      else
        sanitize_attr_map!(raw, allowed: allowed)
      end
      true
    end
    private_class_method :sanitize_attr_hash!

    def allowed_attributes_for(element)
      COMMON_ATTRS + ALLOWED_ATTRS.fetch(element.type, []) +
        ALLOWED_ATTRS.fetch(element.value.to_s.downcase.to_sym, [])
    end
    private_class_method :allowed_attributes_for

    def sanitize_ial!(element)
      ial = element.options[:ial]
      return unless ial.is_a?(Hash)

      refs = ial[:refs]
      safe_refs = refs.is_a?(Array) ? refs.select { |ref| ref.is_a?(String) && SAFE_IAL_REF_PATTERN.match?(ref) } : []
      if safe_refs.empty?
        element.options.delete(:ial)
      else
        element.options[:ial] = { refs: safe_refs }
      end
    end
    private_class_method :sanitize_ial!

    def sanitize_attrs!(element)
      # IAL attributes ({: onclick=...}) are merged by the converter after
      # parsing, so they have to be removed at the AST stage as well; only
      # safe structural :refs (e.g. {:toc}) are preserved.
      sanitize_ial!(element)
      # MathJax's no-attribute path escapes the math value; any attribute
      # switches Kramdown to a raw `$...$` span/div branch.
      if element.type == :math
        element.attr.clear
        return
      end
      # For raw HTML elements the tag name (value), not the kramdown node
      # type, decides which attributes are allowed (e.g. task checkboxes).
      allowed = allowed_attributes_for(element)
      sanitize_attr_map!(element.attr, allowed: allowed)
    end
    private_class_method :sanitize_attrs!

    def sanitize_attr_map!(attrs, allowed:)
      attrs.keys.each do |attr_key|
        str_key = attr_key.to_s
        val = attrs.delete(attr_key)
        next unless allowed.include?(str_key)

        attrs[str_key] = val
      end

      URL_ATTRS.each do |attr_key|
        next unless attrs.key?(attr_key)

        attrs[attr_key] = safe_url?(attrs[attr_key]) ? attrs[attr_key].to_s : "#"
      end

      sanitize_class_attr!(attrs)
      sanitize_id_attr!(attrs)
    end
    private_class_method :sanitize_attr_map!

    def sanitize_class_attr!(attrs)
      return unless attrs.key?("class")

      kept = attrs["class"].to_s.split.select do |token|
        SAFE_CLASS_TOKENS.include?(token) || LANGUAGE_CLASS_PATTERN.match?(token)
      end
      if kept.empty?
        attrs.delete("class")
      else
        attrs["class"] = kept.join(" ")
      end
    end
    private_class_method :sanitize_class_attr!

    def sanitize_id_attr!(attrs)
      return unless attrs.key?("id")

      raw_id = attrs["id"].to_s.strip
      if raw_id.empty?
        attrs.delete("id")
      elsif !raw_id.start_with?(USER_ID_PREFIX)
        attrs["id"] = "#{USER_ID_PREFIX}#{raw_id}"
      else
        attrs["id"] = raw_id
      end
    end
    private_class_method :sanitize_id_attr!

    # GFM's parser assigns heading IDs without consulting explicit IAL IDs, so
    # `# Heading {#user-content-heading}` followed by a plain `# Heading` both
    # end up with `user-content-heading` (Kramdown's converter only dedupes the
    # IDs it generates itself). Rename later collisions with a numeric suffix
    # (the style Kramdown's own counter uses) so no two elements share an id.
    # Only IDs in the `user-content-` namespace reach here after sanitizing.
    def deduplicate_ids!(root)
      used = {}
      abbrev_attrs = rendered_abbrev_attrs(root)
      # Element-valued IALs are reachable through root options as well as
      # :abbreviation nodes; their attr hash is deduplicated only once, via the
      # abbreviation path.
      abbrev_containers = {}.compare_by_identity
      abbrev_attrs.each_value { |attrs| abbrev_containers[attrs] = true }
      seen_abbrev_containers = {}.compare_by_identity

      each_tree_element(root, {}.compare_by_identity) do |node|
        if node.type == :abbreviation
          attrs = abbrev_attrs[node.value.to_s]
          if attrs.is_a?(Hash) && !seen_abbrev_containers[attrs]
            seen_abbrev_containers[attrs] = true
            deduplicate_abbrev_id!(attrs, used)
          end
          next
        end

        # Kramdown's converter ignores :footnote/:footnote_def attributes.
        next if %i[footnote footnote_def].include?(node.type)
        next if abbrev_containers[node.attr]

        id = node.attr["id"].to_s
        next if id.empty?

        node.attr["id"] = unique_id(id, used)
      end
    end
    private_class_method :deduplicate_ids!

    # Kramdown's converter reads `@root.options[:abbrev_attr][el.value]` for
    # every :abbreviation node; definitions with no such node never render, so
    # their IDs must not reserve IDs or act as fragment targets. IAL entries can
    # be plain attribute hashes or Element subtrees whose `attr` holds them.
    def rendered_abbrev_attrs(root)
      abbrev_attrs = root.options[:abbrev_attr]
      return {} unless abbrev_attrs.is_a?(Hash)

      names = []
      each_tree_element(root, {}.compare_by_identity) do |node|
        names << node.value.to_s if node.type == :abbreviation
      end

      names.each_with_object({}) do |name, found|
        next if found.key?(name)

        raw = abbrev_attrs[name]
        container = raw.is_a?(Kramdown::Element) ? raw.attr : raw
        found[name] = container if container.is_a?(Hash)
      end
    end
    private_class_method :rendered_abbrev_attrs

    def deduplicate_abbrev_id!(attrs, used)
      return unless attrs.is_a?(Hash)

      id = attrs["id"].to_s
      attrs["id"] = unique_id(id, used) unless id.empty?
    end
    private_class_method :deduplicate_abbrev_id!

    def unique_id(id, used)
      candidate = id
      suffix = 0
      while used.key?(candidate)
        suffix += 1
        candidate = "#{id}-#{suffix}"
      end
      used[candidate] = true
      candidate
    end
    private_class_method :unique_id

    # Manual fragment links (`[jump](#slug)`) still target the prefixed IDs
    # assigned by sanitize_id_attr!. Rewrite them only when the matching
    # prefixed element exists; unknown fragments and full URLs stay as-is.
    def rewrite_fragment_hrefs!(root)
      nodes = []
      each_tree_element(root, {}.compare_by_identity) { |node| nodes << node }
      # Element-valued abbreviation IALs are visited through root options;
      # unused ones never render, so skip the wrappers here. Rendered ones
      # contribute their IDs from the rendered set below instead.
      abbrev_containers = {}.compare_by_identity
      abbrev_attr = root.options[:abbrev_attr]
      if abbrev_attr.is_a?(Hash)
        abbrev_attr.each_value do |value|
          abbrev_containers[value] = true if value.is_a?(Kramdown::Element)
        end
      end
      ids = nodes.each_with_object({}) do |node, found|
        # Kramdown's converter ignores :footnote/:footnote_def attributes.
        next if %i[footnote footnote_def].include?(node.type)
        # An :abbreviation node's own attributes are never emitted; its
        # rendered ID comes from the abbrev_attr entry added below.
        next if node.type == :abbreviation
        next if abbrev_containers[node]

        id = node.attr["id"].to_s
        found[id] = true unless id.empty?
      end
      # Only rendered abbreviations contribute IDs; their IAL hashes were
      # deduplicated in place alongside element IDs.
      rendered_abbrev_attrs(root).each_value do |attrs|
        id = attrs["id"].to_s
        ids[id] = true unless id.empty?
      end

      nodes.each do |node|
        href = node.attr["href"]
        next unless href.is_a?(String)

        fragment = href[/\A#(.+)\z/, 1]
        next if fragment.nil? || fragment.start_with?(USER_ID_PREFIX)

        target = fragment_target_id(fragment, ids)
        node.attr["href"] = "##{target}" if target
      end
    end
    private_class_method :rewrite_fragment_hrefs!

    # Fragments reach us in the raw spelling the author used (`#Auto%20Heading`,
    # `#Auto-Heading`, `#Auto&#32;Heading`), while the target id is the slugified
    # `user-content-auto-heading`. Normalize like a browser does (percent-decode
    # then entity-decode) and compare both the literal and the slugified form
    # (plus the slug of the raw fragment) against the collected ids; rewrite only
    # when one of them exists.
    def fragment_target_id(fragment, ids)
      normalized = CGI.unescapeHTML(CGI.unescape(fragment.to_s))
      [normalized, auto_slug(normalized), auto_slug(fragment)].each do |candidate|
        prefixed = "#{USER_ID_PREFIX}#{candidate}"
        return prefixed if ids.key?(prefixed)
      end
      nil
    end
    private_class_method :fragment_target_id

    # Mirror Kramdown::Converter::Base#basic_generate_id so manual fragments
    # match the auto-generated heading ids.
    def auto_slug(text)
      slug = text.to_s.gsub(/^[^a-zA-Z]+/, "")
      slug = slug.tr("^a-zA-Z0-9 -", "")
      slug.tr(" ", "-").downcase
    end
    private_class_method :auto_slug

    def each_tree_element(node, seen, &block)
      case node
      when Kramdown::Element
        return if seen[node]

        seen[node] = true
        yield node
        (node.children || []).each { |child| each_tree_element(child, seen, &block) }
        each_tree_element(node.value, seen, &block)
        node.options.each_value { |value| each_tree_element(value, seen, &block) }
      when Array
        node.each { |entry| each_tree_element(entry, seen, &block) }
      when Hash
        node.each_value { |entry| each_tree_element(entry, seen, &block) }
      end
    end
    private_class_method :each_tree_element

    # Entity-encoded, whitespace-split and control-character-obfuscated
    # schemes must be decoded before the scheme check.
    def safe_url?(raw)
      text = raw.to_s
      3.times do
        decoded = CGI.unescapeHTML(text)
        decoded = decoded.gsub(NAMED_URL_ENTITY_PATTERN) { NAMED_URL_ENTITIES[::Regexp.last_match(1).downcase] }
        break if decoded == text

        text = decoded
      end
      text = text.gsub(/[\u0000-\u001F\u007F]/, "").strip
      return true if text.empty? || text.start_with?("#")
      return false if text.start_with?("//")

      scheme = text[%r{\A([^:/?#]*):}, 1]
      return true if scheme.nil?

      ALLOWED_URL_SCHEMES.include?(scheme.downcase)
    end
    private_class_method :safe_url?

    def checkbox_input?(element)
      element.value.to_s.downcase == "input" &&
        %w[checkbox].include?(element.attr["type"].to_s.downcase)
    end
    private_class_method :checkbox_input?
  end
end
