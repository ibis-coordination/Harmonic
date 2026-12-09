# typed: false

module Api::V1
  class VotesController < BaseController
    # Read-only API: index and show inherited from BaseController.
    # To cast a vote, use the markdown UI action: POST /d/:id/actions/vote.

    private

    # Nested under an option or a participant, list only their votes.
    def current_scope
      scope = super
      scope = scope.where(option_id: params[:option_id]) if params[:option_id]
      scope = scope.where(decision_participant_id: params[:participant_id]) if params[:participant_id]
      scope
    end

    def current_resource
      current_scope.find_by(id: params[:id])
    end
  end
end
