import pytest

from robot_notes.outbox import Outbox, QueueFull


def test_restart_preserves_order_and_retries_ambiguous_delivery(tmp_path):
    path = tmp_path / 'outbox.sqlite'
    queue = Outbox(path)
    queue.enqueue({'kind': 'mirror', 'content': 'first'})
    queue.enqueue({'kind': 'mirror', 'content': 'second'})
    delivered = []

    def fail_after_acceptance(operation):
        delivered.append(operation['content'])
        raise OSError('timeout after acceptance')

    assert queue.deliver_one(fail_after_acceptance, lambda error: ('network_error', True)) is False
    resumed = Outbox(path)
    assert resumed.status()['pending'] == 2
    assert resumed.deliver_one(lambda operation: delivered.append(operation['content']))
    assert resumed.deliver_one(lambda operation: delivered.append(operation['content']))
    assert delivered == ['first', 'first', 'second']
    assert resumed.status()['pending'] == 0


def test_permanent_failure_blocks_later_operations(tmp_path):
    queue = Outbox(tmp_path / 'queue.sqlite')
    queue.enqueue({'content': 'first'})
    queue.enqueue({'content': 'second'})

    def deny(operation):
        raise PermissionError('secret server body')

    queue.deliver_one(deny, lambda error: ('auth', False))
    assert not queue.deliver_one(lambda operation: pytest.fail('blocked delivery attempted'))
    assert queue.status() == {'pending': 2, 'blocked': True, 'reason': 'auth', 'expired': 0}
    queue.retry_blocked()
    assert queue.deliver_one(lambda operation: None)


def test_expiry_removes_payload_and_reports_loss(tmp_path):
    now = [100.0]
    path = tmp_path / 'queue.sqlite'
    queue = Outbox(path, retention_seconds=10, clock=lambda: now[0])
    queue.enqueue({'content': 'expired private memory'})
    now[0] = 111.0
    assert not queue.deliver_one(lambda operation: pytest.fail('expired payload sent'))
    assert queue.status()['expired'] == 1
    assert queue.status()['pending'] == 0


def test_capacity_does_not_evict_an_older_write(tmp_path):
    queue = Outbox(tmp_path / 'queue.sqlite', max_operations=1)
    queue.enqueue({'content': 'first'})
    with pytest.raises(QueueFull):
        queue.enqueue({'content': 'second'})
    delivered = []
    assert queue.deliver_one(lambda operation: delivered.append(operation['content']))
    assert delivered == ['first']


def test_second_worker_cannot_deliver_an_inflight_operation(tmp_path):
    path = tmp_path / 'queue.sqlite'
    queue = Outbox(path)
    queue.enqueue({'content': 'first'})
    competing = Outbox(path)
    delivered = []

    def deliver(operation):
        assert not competing.deliver_one(lambda ignored: pytest.fail('duplicate worker'))
        delivered.append(operation['content'])

    assert queue.deliver_one(deliver)
    assert delivered == ['first']


def test_enqueue_remains_available_during_network_delivery(tmp_path):
    path = tmp_path / 'queue.sqlite'
    queue = Outbox(path)
    queue.enqueue({'content': 'first'})
    other = Outbox(path)

    def deliver(operation):
        other.enqueue({'content': 'second'})

    assert queue.deliver_one(deliver)
    assert queue.status()['pending'] == 1
    delivered = []
    assert other.deliver_one(lambda operation: delivered.append(operation['content']))
    assert delivered == ['second']


def test_idempotency_key_retains_first_pending_payload_across_restart(tmp_path):
    path = tmp_path / 'queue.sqlite'
    queue = Outbox(path, max_operations=1)
    queue.enqueue({'content': 'original'}, idempotency_key='stable')
    resumed = Outbox(path, max_operations=1)
    resumed.enqueue({'content': 'changed'}, idempotency_key='stable')
    delivered = []
    assert resumed.deliver_one(lambda operation: delivered.append(operation['content']))
    assert delivered == ['original']
    resumed.enqueue({'content': 'later'}, idempotency_key='stable')
    assert resumed.status()['pending'] == 1


def test_pending_deduplication_does_not_extend_local_expiry(tmp_path):
    now = [0.0]
    queue = Outbox(tmp_path / 'queue.sqlite', retention_seconds=10, clock=lambda: now[0])
    queue.enqueue({'content': 'original'}, idempotency_key='stable')
    now[0] = 9.0
    queue.enqueue({'content': 'duplicate'}, idempotency_key='stable')
    now[0] = 10.0
    assert not queue.deliver_one(lambda operation: pytest.fail('expired effect delivered'))
    assert queue.status()['expired'] == 1
    queue.enqueue({'content': 'new'}, idempotency_key='stable')
    assert queue.status()['pending'] == 1


def test_legacy_prepared_upgrade_is_durable_before_rpc_and_survives_lost_ack(tmp_path):
    queue = Outbox(tmp_path / 'queue.sqlite')
    queue.enqueue({'prepared': {'legacy': True}})
    calls = []

    def upgrade(operation):
        return {'prepared': {'schema': 2, 'idempotency_key': 'frozen'}}

    def lost_ack(operation):
        calls.append(operation)
        raise OSError('lost acknowledgement')

    assert queue.deliver_one(lost_ack, upgrade=upgrade) is False
    resumed = Outbox(tmp_path / 'queue.sqlite')
    assert resumed.deliver_one(lambda operation: calls.append(operation)) is True
    assert calls == [{'prepared': {'schema': 2, 'idempotency_key': 'frozen'}}] * 2


def test_expiry_counts_every_operation_it_deletes_while_the_clock_advances(tmp_path):
    queue = Outbox(tmp_path / 'queue.sqlite', retention_seconds=10, clock=lambda: 0.0)
    queue.enqueue({'content': 'evidence'})
    readings = iter([9.999, 10.0])
    queue.clock = lambda: next(readings, 10.0)
    delivered = []
    queue.deliver_one(lambda operation: delivered.append(operation))
    status = queue.status()
    assert status['pending'] + status['expired'] + len(delivered) == 1
