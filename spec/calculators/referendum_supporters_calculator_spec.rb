# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ReferendumSupportersCalculator do
  describe 'calculating expenditures with duplicate transactions' do
    before do
      import_test_case('spec/fixtures/deduplicate_committee_expenses')

      Election.create(
        name: 'oakland-june-2018',
        location: 'Oakland',
        date: '2018-06-01',
        title: 'Oakland Test Election',
        Start_Date: '2017-01-01',
        End_Date: '2018-07-31',
      )
      Committee.create(
        Filer_ID: '1400467',
        Filer_NamL: 'Protect Oakland Libraries - Yes on D 2018',
        Ballot_Measure: 'D',
        Ballot_Measure_Election: 'oakland-june-2018',
        Support_Or_Oppose: 'S'
      )

      NameToNumber.create(
        election_name: 'oakland-june-2018',
        Measure_Name: 'Supporting a parcel tax measure for the Oakland Public Library on a 2018 ballot.',
        Measure_Number: 'D',
      )

      described_class.new(ballot_measures: [ballot_measure]).fetch
    end

    let(:ballot_measure) do
      Referendum.create(
        election_name: 'oakland-june-2018',
        Measure_number: 'D',
        Short_Title: 'Library Parcel Tax'
      )
    end

    subject { ballot_measure.calculation(:supporting_organizations) }

    it 'removes duplicate transactions but not non-duplicates' do
      expect(subject.length).to eq(1)

      calculation = subject[0]
      # Excludes a $412.60 expenditure from Dec 2017 filed with Bal_Num 'TBD':
      # since 1b8ea7358, Measure_Expenditures matches a non-null Bal_Num only
      # by number, so 'TBD' rows drop out. Counting it gives 145_418.42.
      expect(calculation['amount']).to eq(145_005.82)
    end
  end

  describe 'including committees that have raised, but not spent, money' do
    before do
      import_test_case('spec/fixtures/referendum_supporters_without_expenditures_are_included')

      Election.create(
        name: 'oakland-2018',
        location: 'Oakland',
        date: '2016-11-06',
        title: 'Oakland Test Election',
        Start_Date: '2017-01-01',
        End_Date: '2018-12-31',
      )
      Committee.create(
        Filer_ID: '1410941',
        Filer_NamL: 'Committee for Better Choices, No on Measure AA',
        Ballot_Measure: 'AA',
        Ballot_Measure_Election: 'oakland-2018',
        Support_Or_Oppose: 'O'
      )

      described_class.new(ballot_measures: [ballot_measure]).fetch
    end

    let(:ballot_measure) do
      Referendum.create(
        election_name: 'oakland-2018',
        Measure_number: 'AA',
        Short_Title: "Oakland Children's Initiative",
      )
    end

    subject { ballot_measure.calculation(:opposing_organizations) }

    it 'includes the committee in the supporters list' do
      expect(subject).to_not be_empty
      expect(subject).to include(hash_including('name' => 'Committee for Better Choices, No on Measure AA'))
    end
  end
end
