use std::time::Duration;
use tokio_cron_scheduler::{Job, JobScheduler};

use crate::config::state::{cleanup_expired_rooms, IpRequestCountMap, RoomMap};

pub async fn configure_scheduling(
    ip_request_count_map: IpRequestCountMap,
    message_count_map: IpRequestCountMap,
    rooms: RoomMap,
    channel_idle_ttl: Duration,
) -> Result<(), Box<dyn std::error::Error>> {
    let scheduler = JobScheduler::new().await?;

    scheduler
        .add(Job::new_async("0 0 * * * *", move |_uuid, _l| {
            Box::pin({
                let req_map = ip_request_count_map.clone();
                let msg_map = message_count_map.clone();
                async move {
                    req_map.lock().await.clear();
                    msg_map.lock().await.clear();
                }
            })
        })?)
        .await?;

    scheduler
        .add(Job::new_async("0 */10 * * * *", move |_uuid, _l| {
            Box::pin({
                let rooms = rooms.clone();
                async move {
                    cleanup_expired_rooms(&rooms, channel_idle_ttl).await;
                }
            })
        })?)
        .await?;

    scheduler.start().await?;

    Ok(())
}
