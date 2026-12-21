"""Popups for the player's own milestones, so friends' reaction whispers make sense."""
import pytest
from test_client_compatibility import client_runtime
from test_journal import actor, clock

GROUP = '''
    WoWStatusGroups.announce = nil
    WoWStatusGroups.update("dawnwatch", "")
'''


@pytest.mark.parametrize('edition', ['vanilla', 'forever', 'tbc', 'retail'])
def test_own_level_up_pops_up_in_every_edition(edition):
    lua = client_runtime(edition)
    lua.execute(GROUP)
    lua.eval('fire')('PLAYER_LEVEL_UP', 13)
    lua.execute('''
        WoWStatusPopups.tick()
        local toast = WoWStatusLevelPopup
        assert(toast and toast:IsShown() and toast.item.own)
        assert(toast.message:GetText() == "You reached level 13!", toast.message:GetText())
        -- Nobody to congratulate: no reaction buttons.
        assert(#WoWStatusPopups.reactions(toast.item) == 0)
    ''')


def queue_quest(lua):
    """A shared quest milestone, through the same calls as WoWStatus.lua's queue()."""
    lua.execute('''
        local c = character()
        __event = {id="quest-test", kind="quest", at=time(), data={completed=100}, group_ids=c.group_ids,
            nonce=WoWStatusPopups.newNonce(c)}
        WoWStatusJournal.recordLocal(__event)
        __shown = WoWStatusPopups.own(c, __event)
        WoWStatusPopups.tick()
    ''')


def test_quest_milestone_says_what_you_did_with_the_log_caption():
    lua = actor('Thora')
    clock(lua, 10)
    queue_quest(lua)
    lua.execute('''
        local toast = WoWStatusLevelPopup
        assert(__shown and toast.message:GetText() == "You — Completed 100 quests!", toast.message:GetText())
        assert(toast.heading:GetText() == "QUEST ACHIEVEMENT!")
        local e = WoWStatusJournal.entries()[1]
        assert(toast.detail:GetText() == WoWStatusFlavour.text(e))
        assert(#WoWStatusJournal.entries() == 1) -- Shown, not logged twice.
    ''')


def test_nothing_pops_up_for_deaths_unshared_kinds_or_without_a_group():
    lua = actor('Thora')
    clock(lua, 10)
    lua.eval('fire')('PLAYER_DEAD')
    lua.execute('''
        WoWStatusPopups.tick()
        assert(not (WoWStatusLevelPopup and WoWStatusLevelPopup.item.own))
        character().settings.collection.quest = false
    ''')
    queue_quest(lua)
    assert lua.eval('__shown') is False


def test_the_option_switches_it_off_and_drops_what_is_showing():
    lua = actor('Thora')
    clock(lua, 10)
    queue_quest(lua)
    lua.execute('''
        WoWStatusPreviews.show()
        local tick = WoWStatusNotificationPreviews.own
        assert(tick.kind == "CheckButton" and tick.checked == true and WoWStatusLevelPopup:IsShown())
        tick:SetChecked(false); tick.OnClick(tick)
        assert(WoWStatusDB.popups.own_milestones == false and not WoWStatusLevelPopup:IsShown())
    ''')
    queue_quest(lua)
    assert lua.eval('__shown') is False
    assert lua.eval('WoWStatusLevelPopup:IsShown()') is False


def test_quiet_mode_holds_it_until_you_leave_the_dungeon():
    lua = actor('Thora')
    clock(lua, 10)
    lua.execute('''
        __inside = true
        function IsInInstance() return __inside, __inside and "party" or "none" end
        WoWStatusPopups.setQuiet("enabled", true)
    ''')
    queue_quest(lua)
    assert lua.eval('WoWStatusLevelPopup') is None
    lua.execute('__inside = false; WoWStatusPopups.tick()')
    assert lua.eval('WoWStatusLevelPopup.item.own') is True


def test_the_milestone_comes_before_the_record_it_set():
    lua = actor('Thora')
    clock(lua, 10)
    lua.eval('fire')('PLAYER_LEVEL_UP', 20)
    seen = []
    for at in (11, 12, 18, 25):
        clock(lua, at)
        lua.eval('WoWStatusPopups.tick')()
        heading = lua.eval('WoWStatusLevelPopup.heading.text')
        if not seen or seen[-1] != heading:
            seen.append(heading)
    assert seen[0] == 'LEVEL 20!'


def test_it_reads_naturally_in_nynorsk():
    lua = actor('Thora')
    clock(lua, 10)
    lua.execute('WoWStatusLocale.set("nn")')
    lua.eval('fire')('PLAYER_LEVEL_UP', 13)
    lua.execute('WoWStatusPopups.tick()')
    assert lua.eval('WoWStatusLevelPopup.message:GetText()') == 'Du nådde nivå 13!'
    assert lua.eval('WoWStatusLocale.T("Show my own milestones")') == 'Vis mine eigne milepælar'
