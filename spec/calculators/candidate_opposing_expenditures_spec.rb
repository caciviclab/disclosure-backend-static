# frozen_string_literal: true

require 'spec_helper'

RSpec.describe CandidateOpposingExpenditure do
  describe 'For 2016 candidate Dan Kalb' do
    let(:dan_kalb) do
      Candidate.create(
        election_name: 'oakland-2016',
        Candidate: 'Dan Kalb',
        Committee_Name: 'Re-Elect Dan Kalb Oakland City Council 2016',
        FPPC: '1382408',
        Office: 'City Council District 1',
        Incumbent: 't',
      )
    end

    let(:candidates) { [dan_kalb] }

    before do
      import_test_case('spec/fixtures/candidate_independent_supporting_kalb')

      # independent_candidate_expenditures only counts IEs made during the
      # candidate's election, by committees on the Committees sheet.
      Election.create(
        name: 'oakland-2016',
        location: 'Oakland',
        date: '2016-11-08',
        title: 'Oakland November 8th, 2016 Election',
        Start_Date: '2015-01-01',
        End_Date: '2016-12-31',
      )
      Committee.create(
        Filer_ID: '1342695',
        Filer_NamL: 'East Bay Rental Housing Association PAC',
      )
      Committee.create(
        Filer_ID: '943526',
        Filer_NamL: "Oakland Police Officer's Association - Political Action Committee",
      )

      CandidateOpposingExpenditure.new(candidates: candidates).fetch
    end

    subject { dan_kalb.calculation(:total_opposing) }

    it 'calculates the correct value' do
      # Note that this should include only IND expenditures, not IKD or MON.
      expect(subject).to eq(13_241.65)
    end
  end
end
