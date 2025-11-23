module RedmineHelpdesk
  module MailerPatch
    def self.included(base)
      base.send(:include, InstanceMethods)

      base.class_eval do
        alias_method :issue_edit_without_helpdesk, :issue_edit
        alias_method :issue_edit, :issue_edit_with_helpdesk
      end
    end

    module InstanceMethods

      # Always send email to owner-email if journal.send_to_owner == true
      def issue_edit_with_helpdesk(user, journal)
        issue = journal.journalized

        redmine_headers 'Project' => issue.project.identifier,
                        'Issue-Id' => issue.id,
                        'Issue-Author' => issue.author.login,
                        'Issue-Tracker' => issue.tracker
        redmine_headers 'Issue-Assignee' => issue.assigned_to.login if issue.assigned_to
        message_id journal
        references issue
        @journal = journal
        @journal_details = journal.visible_details
        @issue = issue

        # Process reply separator
        begin
          sep_field = CustomField.find_by_name('helpdesk-reply-separator')
          reply_separator = issue.project.custom_value_for(sep_field).try(:value)
          if reply_separator.present? && journal.notes.present?
            journal.notes = journal.notes.gsub(/#{reply_separator}.*/m, '')
            journal.save(validate: false)
          end
        rescue => e
          Rails.logger.error "Helpdesk: error in reply separator processing: #{e.message}"
        end

        # Determine owner-email recipient
        alternative_user = nil
        if journal.send_to_owner == true
          begin
            owner_cf = CustomField.find_by_name('owner-email')
            owner_email = issue.custom_value_for(owner_cf).try(:value).to_s.strip

            if owner_email.present?
              alternative_user = owner_email
              Rails.logger.info "Helpdesk: directing email to support client #{owner_email}"
            else
              Rails.logger.warn "Helpdesk: owner-email field is blank; defaulting to journal user"
            end

          rescue => e
            Rails.logger.error "Helpdesk: error retrieving owner-email: #{e.message}"
          end
        end

        # Collect CC (only when emailing owner)
        cc_users = nil
        if alternative_user.present?
          begin
            cc_field = CustomField.find_by_name('cc-handling')
            cc_value = CustomValue.where(
              "customized_id = ? AND custom_field_id = ?", issue.project.id, cc_field.id
            ).first

            if cc_value && cc_value.value.present?
              cc_users = cc_value.value.split(',').map(&:strip)
              Rails.logger.info "Helpdesk: CC to #{cc_users.inspect}"
            end

          rescue => e
            Rails.logger.error "Helpdesk: error determining CC recipients: #{e.message}"
          end
        end

        # Build subject
        subject = "[#{issue.project.name} - #{issue.tracker.name} ##{issue.id}] "
        subject += "(#{issue.status.name}) " if journal.new_value_for('status_id') && Setting.show_status_changes_in_mail_subject?
        subject += issue.subject

        # Final recipient (owner OR Redmine user)
        final_recipient = alternative_user || user
        @user = final_recipient

        @issue_url = url_for(controller: 'issues', action: 'show', id: issue, anchor: "change-#{journal.id}")

        mail(
          to: final_recipient,
          cc: cc_users,
          subject: subject
        )
      end

    end
  end
end

Mailer.send(:include, ::RedmineHelpdesk::MailerPatch)
