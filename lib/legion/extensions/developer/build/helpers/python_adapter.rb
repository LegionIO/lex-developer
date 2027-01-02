# frozen_string_literal: true

require 'digest/sha2'

module Legion
  module Extensions
    module Developer
      module Build
        module Helpers
          # The Python adapter only handles declared artifact bytes. Execution is
          # delegated to Exec's pinned PublicPythonCall boundary by Construction.observe.
          module PythonAdapter
            extend self

            PYTHON_RUNTIME = /\Acpython-\d+\.\d+\z/
            PYTHON_CALLABLE = /\A[A-Za-z_][A-Za-z0-9_.]*:[A-Za-z_][A-Za-z0-9_]*\z/
            PYTHON_CONVENTIONS = %w[module package standalone].freeze
            PYTHON_MODES = %w[100644 100755].freeze

            def inspect_project(assignment:, sources:, **)
              return { success: false, reason: :unsupported_project_checks } if assignment.is_a?(Hash) && Array(assignment[:required_checks]).any?

              return { success: false, reason: :unsupported_project } unless valid_sources?(sources: sources)

              contract = configuration(assignment: assignment)
              return contract unless contract[:success]
              return { success: false, reason: :unsupported_project } unless declared_layout?(contract: contract, sources: sources)
              return { success: false, reason: :unsupported_project } unless declared_dependencies?(contract: contract, sources: sources)
              return { success: false, reason: :unsupported_project } unless source_manifest_valid?(assignment: assignment, sources: sources)

              {
                success: true, adapter: 'python', runtime_ref: contract[:runtime_ref], roots: contract[:roots],
                entry: contract[:entry], callable: contract[:callable], convention: contract[:convention],
                dependencies: contract[:dependencies], file_tree: sources.keys.sort,
                docs: sources.select { |path, _| ::File.basename(path).match?(/\A(?:README|CHANGELOG)/i) },
                sources: sources, manifest: manifest(sources: sources), pyproject: pyproject(sources: sources)
              }
            end

            def context(assignment:, sources:, ordinary_context: nil, **)
              inspected = inspect_project(assignment: assignment, sources: sources)
              return inspected unless inspected[:success]

              ordinary = ordinary_context || omitted_context
              return ordinary unless ordinary[:success]

              {
                success:     true,
                context:     {
                  docs: inspected[:docs], file_tree: inspected[:file_tree], relevant_files: ordinary[:relevant_files]
                },
                consumption: ordinary[:consumption]
              }
            end

            def apply(assignment:, sources:, proposal:, **)
              inspected = inspect_project(assignment: assignment, sources: sources)
              return inspected unless inspected[:success]

              prepared = approved_proposal(assignment: assignment, sources: sources, proposal: proposal)
              return prepared unless prepared[:success]

              result = prepared[:edits].reduce(sources.dup) do |working, edit|
                apply_edit(sources: working, edit: edit, format: prepared[:format])
              end
              applied_result(assignment: assignment, sources: result, prepared: prepared)
            end

            def approved_proposal(assignment:, sources:, proposal:, **)
              return { success: false, reason: :invalid_proposal } unless proposal.is_a?(Hash) && proposal[:edits].is_a?(Array) && proposal[:edits].any?
              return { success: false, reason: :unsupported_edit } unless %w[whole_file create remove].include?(proposal[:format])
              return { success: false, reason: :invalid_proposal } unless proposal_valid?(proposal: proposal)

              paths = proposal[:edits].map { |edit| edit[:path] }
              return { success: false, reason: :invalid_proposal } unless paths.uniq.size == paths.size
              return { success: false, reason: :invalid_proposal } unless proposal[:edits].all? do |edit|
                permitted?(assignment: assignment, edit: edit, sources: sources)
              end

              { success: true, edits: proposal[:edits], format: proposal[:format], paths: paths }
            end

            def applied_result(assignment:, sources:, prepared:, **)
              return { success: false, reason: :invalid_proposal } unless valid_sources?(sources: sources)

              contract = configuration(assignment: assignment)
              return { success: false, reason: :unsupported_project } unless declared_layout?(contract: contract, sources: sources)
              return { success: false, reason: :unsupported_project } unless declared_dependencies?(contract: contract, sources: sources)

              {
                success: true, sources: sources.freeze, manifest: manifest(sources: sources), diff: prepared[:edits],
                affected_paths: prepared[:paths].sort
              }
            end

            def configuration(assignment:, **)
              contract = assignment.is_a?(Hash) ? assignment[:adapter] : nil
              return { success: false, reason: :unsupported_project } unless contract.is_a?(Hash)
              return { success: false, reason: :adapter_unavailable } unless contract[:name] == 'python'
              return { success: false, reason: :unsupported_project } unless assignment[:adapter_ref] == contract[:ref] &&
                                                                             assignment[:adapter_revision] == contract[:revision]
              return { success: false, reason: :unsupported_project } unless valid_contract?(contract: contract)
              return { success: false, reason: :runtime_unavailable } unless PYTHON_RUNTIME.match?(contract[:runtime_ref].to_s)

              { success: true, **contract.slice(:ref, :revision, :name, :roots, :runtime_ref, :entry, :callable, :convention, :dependencies) }
            end

            def valid_contract?(contract:, **)
              identifier?(value: contract[:ref]) && contract[:revision].is_a?(Integer) && contract[:revision].positive? &&
                roots?(value: contract[:roots]) && source_path?(value: contract[:entry]) &&
                PYTHON_CALLABLE.match?(contract[:callable].to_s) && PYTHON_CONVENTIONS.include?(contract[:convention]) &&
                dependencies?(value: contract[:dependencies])
            end

            def valid_sources?(sources:, **)
              sources.is_a?(Hash) && sources.any? && sources.all? do |path, bytes|
                source_path?(value: path) && text?(value: bytes)
              end
            end

            def declared_layout?(contract:, sources:, **)
              python_files = sources.keys.select { |path| path.end_with?('.py') }
              return false if python_files.empty? || !sources.key?(contract[:entry]) || !contract[:entry].end_with?('.py')
              return false unless python_files.all? { |path| contract[:roots].any? { |root| under_root?(path: path, root: root) } }
              return false unless contract[:roots].any? { |root| under_root?(path: contract[:entry], root: root) }

              contract[:convention] != 'package' || package_layout?(entry: contract[:entry], roots: contract[:roots], sources: sources)
            end

            def declared_dependencies?(contract:, sources:, **)
              pyproject_bytes = sources['pyproject.toml']
              return true unless pyproject_bytes

              declared = contract[:dependencies].map { |dependency| dependency[:name].downcase }
              static_dependency_names(bytes: pyproject_bytes).all? { |name| declared.include?(name.downcase) }
            end

            def source_manifest_valid?(assignment:, sources:, **)
              manifest = assignment[:source_manifest]
              return true unless manifest
              return false unless manifest.is_a?(Hash) && manifest[:entries].is_a?(Array)

              entries = manifest[:entries]
              entries.size == sources.size && entries.all? do |entry|
                entry.is_a?(Hash) && source_path?(value: entry[:path]) && PYTHON_MODES.include?(entry[:mode]) &&
                  sources.key?(entry[:path]) && entry[:byte_length] == sources[entry[:path]].bytesize &&
                  entry[:sha256] == Digest::SHA256.hexdigest(sources[entry[:path]])
              end
            end

            def proposal_valid?(proposal:, **)
              proposal[:edits].all? do |edit|
                case proposal[:format]
                when 'whole_file'
                  edit.is_a?(Hash) && edit.keys.sort == %i[after before path] && source_path?(value: edit[:path]) &&
                    text?(value: edit[:before]) && text?(value: edit[:after])
                when 'create'
                  edit.is_a?(Hash) && edit.keys.sort == %i[content path] && source_path?(value: edit[:path]) && text?(value: edit[:content])
                when 'remove'
                  edit.is_a?(Hash) && edit.keys.sort == %i[before path] && source_path?(value: edit[:path]) && text?(value: edit[:before])
                else
                  false
                end
              end
            end

            def permitted?(assignment:, edit:, sources:, **)
              legal_edits = assignment[:permitted_edits]
              return false unless legal_edits.is_a?(Array)

              legal = legal_edits.find { |item| item.is_a?(Hash) && item[:path] == edit[:path] }
              return false unless legal

              if edit_action(edit: edit) == 'create'
                legal[:action] == 'create' && legal[:expected_absence] == true && !sources.key?(edit[:path])
              else
                permitted_existing_edit?(legal: legal, edit: edit, sources: sources)
              end
            end

            def permitted_existing_edit?(legal:, edit:, sources:, **)
              action = edit_action(edit: edit)
              before = sources[edit[:path]]
              return false unless before.is_a?(String) && before.b == edit[:before].b &&
                                  legal[:prior_digest] == Digest::SHA256.hexdigest(edit[:before]) && legal[:action] == action

              action == 'remove' || edit[:after].b != edit[:before].b
            end

            def apply_edit(sources:, edit:, format:, **)
              case format
              when 'whole_file' then sources.merge(edit[:path] => edit[:after])
              when 'create' then sources.merge(edit[:path] => edit[:content])
              when 'remove' then sources.except(edit[:path])
              end
            end

            def edit_action(edit:, **)
              return 'create' if edit.key?(:content)
              return 'remove' unless edit.key?(:after)

              'replace'
            end

            def package_layout?(entry:, roots:, sources:, **)
              root = roots.select { |candidate| under_root?(path: entry, root: candidate) }.max_by(&:length)
              prefix = root == '.' ? [] : root.split('/')
              directories = entry.split('/')[0...-1]
              packages = directories.drop(prefix.length)
              return false if packages.empty?

              packages.each_index.all? do |index|
                sources.key?((prefix + packages[0..index] + ['__init__.py']).join('/'))
              end
            end

            def pyproject(sources:, **)
              bytes = sources['pyproject.toml']
              return unless bytes

              {
                path: 'pyproject.toml', byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes),
                dependencies: static_dependency_names(bytes: bytes)
              }
            end

            def static_dependency_names(bytes:, **)
              collecting = false
              names = []
              bytes.each_line do |line|
                collecting = true if line.match?(/^\s*dependencies\s*=\s*\[/)
                if collecting
                  names.concat(line.scan(/["']([A-Za-z0-9][A-Za-z0-9_.-]*)[^"']*["']/).flatten)
                  collecting = false if line.include?(']')
                end
              end
              names.uniq
            end

            def roots?(value:, **)
              value.is_a?(Array) && value.any? && value.uniq.size == value.size && value.all? { |root| root == '.' || source_path?(value: root) }
            end

            def dependencies?(value:, **)
              value.is_a?(Array) && value.all? do |dependency|
                dependency.is_a?(Hash) && identifier?(value: dependency[:name]) && identifier?(value: dependency[:revision])
              end
            end

            def under_root?(path:, root:, **)
              root == '.' || path == root || path.start_with?("#{root}/")
            end

            def source_path?(value:, **)
              value.is_a?(String) && value.valid_encoding? && value.match?(%r{\A(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+\z}) &&
                !value.include?('\\') && !value.split('/').intersect?(%w[. ..])
            end

            def identifier?(value:, **)
              value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, 255) && !value.include?("\0")
            end

            def text?(value:, **)
              value.is_a?(String) && value.valid_encoding?
            end

            def manifest(sources:, **)
              sources.sort.to_h do |path, bytes|
                [path, { byte_length: bytes.bytesize, sha256: Digest::SHA256.hexdigest(bytes) }]
              end
            end

            def omitted_context(**)
              { success: true, relevant_files: [], consumption: { state: :omitted, reason: :context_not_supplied } }
            end
          end
        end
      end
    end
  end
end
