module RedmineHelpdesk
  module MailHandlerPatch
    def self.included(base) # :nodoc:
      base.send(:include, InstanceMethods)

      base.class_eval do
        # Patch dispatch_to_default immediately
        unless method_defined?(:dispatch_to_default_without_helpdesk)
          alias_method :dispatch_to_default_without_helpdesk, :dispatch_to_default
          alias_method :dispatch_to_default, :dispatch_to_default_with_helpdesk
          Rails.logger.info "[HelpdeskPatch] Aliased dispatch_to_default"
        end

        # Patch receive_issue_reply safely if it exists
        if instance_methods.include?(:receive_issue_reply) &&
           !instance_methods.include?(:receive_issue_reply_without_helpdesk)
          alias_method :receive_issue_reply_without_helpdesk, :receive_issue_reply
          alias_method :receive_issue_reply, :receive_issue_reply_with_helpdesk
          Rails.logger.info "[HelpdeskPatch] Aliased receive_issue_reply"
        end
      end
    end

    module InstanceMethods
      private

      # Overrides dispatch_to_default to handle helpdesk logic
      def dispatch_to_default_with_helpdesk
        Rails.logger.info "[HelpdeskPatch] dispatch_to_default_with_helpdesk START"

        issue = nil
        begin
          issue = dispatch_to_default_without_helpdesk
          Rails.logger.info "[HelpdeskPatch] dispatch_to_default_without_helpdesk returned issue ##{issue&.id}"
        rescue => e
          Rails.logger.error "[HelpdeskPatch] Error calling original dispatch_to_default: #{e.class} - #{e.message}"
        end

        return unless issue

        begin
          issue.reload
          Rails.logger.debug "[HelpdeskPatch] Reloaded issue ##{issue.id} to prevent stale object errors"

          # Determine roles
          roles = issue.author.roles_for_project(issue.project)
          Rails.logger.debug "[HelpdeskPatch] Roles for issue author: #{roles.map(&:name).join(', ')}"

          # Only act if author is Anonymous or has permission
          if issue.author.is_a?(AnonymousUser) || roles.any? { |r| r.allowed_to?(:treat_user_as_supportclient) }
            Rails.logger.info "[HelpdeskPatch] Handling helpdesk email for issue ##{issue.id}"

            # --- CC handling ---
            cc_value = nil
            begin
              cc_field = custom_field_value(issue.project, 'cc-handling')
              if @email&.cc.present? && cc_field&.value.to_s == '1'
                cc_value = @email[:cc].formatted.join(', ')
                copy_to_field = custom_field_value(issue, 'copy-to')
                if copy_to_field
                  copy_to_field.value = cc_value
                  copy_to_field.save(validate: false)
                  Rails.logger.info "[HelpdeskPatch] CC saved to 'copy-to': #{cc_value}"
                else
                  Rails.logger.warn "[HelpdeskPatch] 'copy-to' field not found"
                end
              end
            rescue => e
              Rails.logger.warn "[HelpdeskPatch] CC handling failed: #{e.message}"
            end

            # --- Prepend email details to description ---
            issue.description = email_details + (issue.description || "")
            begin
              issue.save(validate: false)
              Rails.logger.info "[HelpdeskPatch] Prepended email details to issue ##{issue.id}"
            rescue ActiveRecord::StaleObjectError
              Rails.logger.warn "[HelpdeskPatch] StaleObjectError on issue ##{issue.id}, retrying save"
              issue.reload
              issue.save(validate: false)
            end

            # --- Owner-email handling ---
            begin
              owner_cf = custom_field_value(issue, 'owner-email')
              sender_email = @email&.from&.first&.to_s
              if owner_cf.nil?
                Rails.logger.warn "[HelpdeskPatch] 'owner-email' field not found"
              elsif owner_cf.value.to_s.strip.empty? && sender_email.present?
                owner_cf.value = sender_email
                owner_cf.save(validate: false)
                Rails.logger.info "[HelpdeskPatch] owner-email set to #{sender_email} for issue ##{issue.id}"
              else
                Rails.logger.debug "[HelpdeskPatch] owner-email already set: #{owner_cf.value}"
              end
            rescue => e
              Rails.logger.warn "[HelpdeskPatch] owner-email assignment failed: #{e.message}"
            end

            # --- Send email to support client ---
            if sender_email.present?
              Rails.logger.info "[HelpdeskPatch] Sending supportclient email to #{sender_email}, cc: #{cc_value.inspect}"
              begin
                HelpdeskMailer.email_to_supportclient(issue, recipient: sender_email, carbon_copy: cc_value).deliver_now
                Rails.logger.info "[HelpdeskPatch] Supportclient email sent successfully"
              rescue => e
                Rails.logger.error "[HelpdeskPatch] Failed to send supportclient email: #{e.message}"
              end
            else
              Rails.logger.warn "[HelpdeskPatch] No sender email; email not sent"
            end
          else
            Rails.logger.debug "[HelpdeskPatch] Issue author does not require helpdesk handling"
          end

        rescue => e
          Rails.logger.error "[HelpdeskPatch] Error in dispatch_to_default_with_helpdesk: #{e.class} - #{e.message}"
        end

        after_dispatch_to_default_hook(issue)
        Rails.logger.info "[HelpdeskPatch] dispatch_to_default_with_helpdesk END for issue ##{issue&.id}"
        issue
      end

      # Patch receive_issue_reply to add email details to journals
      def receive_issue_reply_with_helpdesk(issue_id, from_journal = nil)
        Rails.logger.info "[HelpdeskPatch] receive_issue_reply_with_helpdesk START for issue ##{issue_id}"

        issue = Issue.find_by_id(issue_id)
        unless issue
          Rails.logger.warn "[HelpdeskPatch] Issue ##{issue_id} not found"
          return
        end

        begin
          # Reopen closed issues if configured
          reopen_cf = custom_field_value(issue.project, 'reopen-issues-with')
          if issue.closed? && reopen_cf&.value.present?
            status = IssueStatus.find_by(name: reopen_cf.value)
            if status
              issue.status = status
              issue.save(validate: false)
              Rails.logger.info "[HelpdeskPatch] Reopened issue ##{issue.id} with status '#{status.name}'"
            else
              Rails.logger.warn "[HelpdeskPatch] Reopen status '#{reopen_cf.value}' not found"
            end
          end

          # Call original method
          journal = receive_issue_reply_without_helpdesk(issue_id, from_journal)
          Rails.logger.debug "[HelpdeskPatch] Original receive_issue_reply returned journal ##{journal&.id}"

          # Prepend email details to journal
          if journal
            journal.notes = email_details + (journal.notes || "")
            journal.save(validate: false)
            Rails.logger.info "[HelpdeskPatch] Prepended email details to journal ##{journal.id}"
          end

          Rails.logger.info "[HelpdeskPatch] receive_issue_reply_with_helpdesk END for issue ##{issue.id}"
          journal

        rescue => e
          Rails.logger.error "[HelpdeskPatch] Error in receive_issue_reply_with_helpdesk: #{e.class} - #{e.message}"
        end
      end

      # Fetch custom field value for a project or issue
      def custom_field_value(obj, name)
        Rails.logger.debug "[HelpdeskPatch] Fetching custom field '#{name}' for #{obj.class.name} ##{obj.id}"
        custom_field = CustomField.find_by(name: name)
        return nil unless custom_field

        CustomValue.where(customized: obj, custom_field_id: custom_field.id).first
      rescue => e
        Rails.logger.warn "[HelpdeskPatch] custom_field_value lookup failed: #{e.message}"
        nil
      end

      # Generate email details string
      def email_details
        Rails.logger.debug "[HelpdeskPatch] Building email details string"
        details = "From: " + (@email[:from]&.formatted&.first.to_s || "") + "\n"
        details << "To:   " + (@email[:to]&.formatted&.join(', ') || "") + "\n"
        details << "Cc:   " + (@email[:cc]&.formatted&.join(', ') || "") + "\n"
        details << "Date: " + (@email[:date].to_s || "") + "\n"
        "<pre>\n" + Mail::Encodings.unquote_and_convert_to(details, 'utf-8') + "</pre>\n\n"
      end

      def after_dispatch_to_default_hook(issue)
        Rails.logger.debug "[HelpdeskPatch] after_dispatch_to_default_hook called for issue ##{issue&.id}"
      end

    end # InstanceMethods
  end # MailHandlerPatch
end # RedmineHelpdesk

# Include patch safely
if defined?(MailHandler) && !MailHandler.included_modules.include?(RedmineHelpdesk::MailHandlerPatch)
  MailHandler.send(:include, RedmineHelpdesk::MailHandlerPatch)
  Rails.logger.info "[HelpdeskPatch] MailHandlerPatch included successfully"
end
