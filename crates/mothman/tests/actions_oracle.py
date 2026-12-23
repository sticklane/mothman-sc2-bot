"""Build action request and response wire fixtures with the official Python messages."""

import json

from s2clientprotocol import error_pb2 as err
from s2clientprotocol import sc2api_pb2 as api

MAX_TAG = (1 << 64) - 1
MAX_ID = (1 << 32) - 1


def unit_action(ability, tags, queue):
    action = api.Action()
    unit = action.action_raw.unit_command
    unit.ability_id = ability
    unit.unit_tags.extend(tags)
    unit.queue_command = queue
    return action


move = unit_action(16, [1, MAX_TAG, 5], False)
move.action_raw.unit_command.target_world_space_pos.x = 0.0
move.action_raw.unit_command.target_world_space_pos.y = 42.75
attack = unit_action(23, [MAX_TAG, 1], True)
attack.action_raw.unit_command.target_unit_tag = MAX_TAG - 1
cancel = unit_action(3659, [9], False)
cancel_last = unit_action(3671, [9, 12], False)
camera = api.Action()
camera.action_raw.camera_move.center_world_space.CopyFrom(
    type(camera.action_raw.camera_move.center_world_space)(x=111.25, y=39.25, z=0.0)
)


def request(actions, request_id=None):
    req = api.Request()
    req.action.actions.extend(actions)
    if request_id is not None:
        req.id = request_id
    return req


def observation():
    res = api.Response()
    res.observation.observation.game_loop = 517
    return res


ack = api.Response(id=MAX_ID, status=api.in_game)
ack.action.result.extend([err.Success, err.CantQueueThatOrder, err.Error, err.Cooldown, err.Success])
camera_ack = api.Response()
camera_ack.action.result.append(err.Success)
request_error = api.Response(error=["not in a game", "request rejected"])
deferred = observation()
deferred.observation.action_errors.add(unit_tag=MAX_TAG, ability_id=23, result=err.Cooldown)
deferred.observation.action_errors.add(ability_id=MAX_TAG - 1, result=err.NotEnoughMinerals)
deferred.observation.action_errors.add(unit_tag=9)

payloads = {
    "group_no_id": request([move]),
    "unit_zero_id": request([attack], 0),
    "cancel": request([cancel, cancel_last], 44),
    "camera": request([camera]),
    "mixed": request([move, attack, cancel, cancel_last, camera], MAX_ID),
    "ack": ack,
    "camera_ack": camera_ack,
    "request_error": request_error,
    "deferred_errors": deferred,
    "no_errors": observation(),
}
print(json.dumps({name: list(msg.SerializeToString()) for name, msg in payloads.items()}))
