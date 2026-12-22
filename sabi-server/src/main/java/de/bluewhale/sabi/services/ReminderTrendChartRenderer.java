/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services;

import org.jfree.chart.ChartFactory;
import org.jfree.chart.JFreeChart;
import org.jfree.chart.axis.DateAxis;
import org.jfree.chart.plot.PlotOrientation;
import org.jfree.chart.plot.XYPlot;
import org.jfree.chart.renderer.AbstractRenderer;
import org.jfree.chart.renderer.xy.XYLineAndShapeRenderer;
import org.jfree.data.xy.XYSeries;
import org.jfree.data.xy.XYSeriesCollection;

import javax.imageio.ImageIO;
import java.awt.BasicStroke;
import java.awt.Color;
import java.awt.Font;
import java.awt.Graphics2D;
import java.awt.Rectangle;
import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.text.SimpleDateFormat;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Locale;
import java.util.TimeZone;
import java.util.concurrent.TimeUnit;

/**
 * Server-side PNG renderer for the inline trend charts of the measurement reminder email
 * (sabi-69, block C). Emails cannot execute JavaScript, so one small line chart per overdue
 * unit is rendered here and embedded as a CID-referenced attachment (RFC 2387).
 *
 * @author Stefan Schubert
 */
public final class ReminderTrendChartRenderer {

    /** Chart image size in pixels — inline width that fits typical email client content areas. */
    static final int WIDTH = 640;
    static final int HEIGHT = 280;

    /** Brand dark green (matches the UI style guide save-button color). */
    private static final Color LINE_COLOR = new Color(0x06, 0x5F, 0x46);
    private static final Color GRID_COLOR = new Color(0xD9, 0xE2, 0xE1);

    private ReminderTrendChartRenderer() {
    }

    /**
     * Renders the newest-first measurement history as a small PNG line chart.
     *
     * @param points  newest-first measurement points (already limited by the caller)
     * @param title   localized chart title, e.g. "Verlauf von NO3 (mg/l) (letzte 14 Messungen)"
     * @param locale  used for the date tick labels
     * @return PNG bytes, never null
     */
    public static byte[] renderPng(List<MeasurementReminderEmail.OverdueUnit.DataPoint> points, String title, Locale locale) {
        if (points == null || points.isEmpty()) {
            throw new IllegalArgumentException("At least one measurement point is required to render a trend chart");
        }
        XYSeries series = new XYSeries(title);
        long minMilli = Long.MAX_VALUE;
        long maxMilli = Long.MIN_VALUE;
        for (MeasurementReminderEmail.OverdueUnit.DataPoint point : points) {
            // Stored timestamps are local dates; encode in UTC so tick labels match the
            // recorded dates regardless of the server's time zone.
            long millis = point.measuredOn().toInstant(ZoneOffset.UTC).toEpochMilli();
            minMilli = Math.min(minMilli, millis);
            maxMilli = Math.max(maxMilli, millis);
            series.add(millis, point.value());
        }

        XYSeriesCollection dataset = new XYSeriesCollection(series);
        JFreeChart chart = ChartFactory.createXYLineChart(
                title, null, "Value", dataset, PlotOrientation.VERTICAL, false, false, false);
        chart.setAntiAlias(true);
        chart.setBackgroundPaint(Color.WHITE);

        XYPlot plot = chart.getXYPlot();
        plot.setBackgroundPaint(Color.WHITE);
        plot.setOutlineVisible(false);
        plot.setRangeGridlinePaint(GRID_COLOR);

        DateAxis domainAxis = new DateAxis();
        domainAxis.setTimeZone(TimeZone.getTimeZone("UTC"));
        // A single measurement point would produce a zero span → pad so the axis can range.
        long span = maxMilli - minMilli;
        long pad = (span <= 1L) ? TimeUnit.DAYS.toMillis(3)
                : Math.max(span / 20, TimeUnit.HOURS.toMillis(6));
        domainAxis.setRange(minMilli - pad, maxMilli + pad);
        SimpleDateFormat tickFormat = new SimpleDateFormat("dd.MM.", locale);
        tickFormat.setTimeZone(TimeZone.getTimeZone("UTC"));
        domainAxis.setDateFormatOverride(tickFormat);
        domainAxis.setTickLabelFont(new Font(Font.SANS_SERIF, Font.PLAIN, 10));
        plot.setDomainAxis(domainAxis);

        plot.getRangeAxis().setTickLabelFont(new Font(Font.SANS_SERIF, Font.PLAIN, 10));

        AbstractRenderer renderer = (AbstractRenderer) plot.getRenderer();
        renderer.setSeriesPaint(0, LINE_COLOR);
        renderer.setSeriesStroke(0, new BasicStroke(2f));
        ((XYLineAndShapeRenderer) plot.getRenderer()).setSeriesShapesVisible(0, true);

        chart.getTitle().setFont(new Font(Font.SANS_SERIF, Font.BOLD, 13));

        BufferedImage image = new BufferedImage(WIDTH, HEIGHT, BufferedImage.TYPE_INT_ARGB);
        Graphics2D g2 = image.createGraphics();
        try {
            chart.draw(g2, new Rectangle(WIDTH, HEIGHT));
        } finally {
            g2.dispose();
        }

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try {
            ImageIO.write(image, "png", out);
        } catch (IOException e) {
            // ImageIO always registers the PNG writer — treat as a programming error.
            throw new IllegalStateException("PNG encoder missing for reminder trend chart", e);
        }
        return out.toByteArray();
    }
}
