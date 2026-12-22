/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.webclient.controller;

import de.bluewhale.sabi.model.AquariumTo;
import de.bluewhale.sabi.model.ParameterTo;
import de.bluewhale.sabi.model.UnitTo;
import de.bluewhale.sabi.webclient.CDIBeans.UserSession;
import de.bluewhale.sabi.webclient.apigateway.MeasurementService;
import jakarta.validation.constraints.NotNull;
import lombok.extern.slf4j.Slf4j;
import software.xdev.chartjs.model.charts.LineChart;
import software.xdev.chartjs.model.color.Color;
import software.xdev.chartjs.model.data.LineData;
import software.xdev.chartjs.model.dataset.LineDataset;
import software.xdev.chartjs.model.options.Legend;
import software.xdev.chartjs.model.options.LineOptions;
import software.xdev.chartjs.model.options.Plugins;
import software.xdev.chartjs.model.options.Title;
import software.xdev.chartjs.model.options.animation.Animation;
import software.xdev.chartjs.model.options.animation.AnimationType;
import software.xdev.chartjs.model.options.animation.Animations;
import software.xdev.chartjs.model.options.elements.Fill;
import software.xdev.chartjs.model.options.elements.Line;
import software.xdev.chartjs.model.options.elements.LineElements;

import java.math.BigDecimal;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * Some Tools that are required in more than one controller, and that are not supposed to be double implemented.
 *
 * @author Stefan Schubert
 */
@Slf4j
public abstract class AbstractControllerTools {

    /** Number of latest measurement points shown in the "recent" trend charts. */
    protected static final int MAX_GRAPH_RECORDS = 14;

    /**
     * Used to request the Unitsign, when all you have is a reference Id.
     *
     * @param unitId technical key of the Unit.
     * @return "N/A" if unitId is unknown
     */
    @NotNull
    public String getUnitSignForId(Integer unitId, List<UnitTo> fromUnitList) {
        // TODO STS (13.04.21): Improvement: instead of providing the list of known units those should be fetched here
        // wee need to change the auth scope on the api for this
        String result = "N/A";
        if (unitId != null) {
            for (UnitTo unitTo : fromUnitList) {
                if (unitTo.getId().equals(unitId)) {
                    result = unitTo.getUnitSign();
                    break;
                }
            }
        }
        if (result.equals("N/A") && unitId != null && unitId != 0) {
            // unitId=0 is the primitive default (MeasurementTo.unitId not yet set) – no warning needed
            log.warn("Could not determine the unit sign for unitID: {}", unitId);
        }
        return result;
    }

    /**
     * Used to request the UnitDescription, when all you have is a reference Id.
     *
     * @param unitId technical key of the Unit.
     * @return "N/A" if unitId is unknown
     */
    @NotNull
    public String getUnitDescriptionForId(Integer unitId, List<UnitTo> fromUnitList) {
        // TODO STS (13.04.21): Improvement: instead of providing the list of known units those should be fetched here
        // we need to change the auth scope on the api for this
        String result = "";
        if (unitId != null) {
            for (UnitTo unitTo : fromUnitList) {
                if (unitTo.getId().equals(unitId)) {
                    result = unitTo.getDescription();
                    break;
                }
            }
        }
        if (result.equals("") && unitId != null && unitId != 0) {
            // unitId=0 is the primitive default (MeasurementTo.unitId not yet set) – no warning needed
            log.warn("Could not determine the unit description for unitID: {}", unitId);
        }
        return result;
    }

    /**
     * Used to request the TankName, when all you have is a reference Id.
     *
     * @param tankId technical key of the Tank.
     * @return "N/A" if tankId is unknown
     */
    @NotNull
    public String getTankNameForId(Long tankId, List<AquariumTo> tanks) {
        String result = "N/A";
        if (tankId != null) {
            for (AquariumTo aquariumTo : tanks) {
                if (aquariumTo.getId().equals(tankId)) {
                    result = aquariumTo.getDescription();
                    break;
                }
            }
        }
        if (result.equals("N/A")) {
            log.warn("Could not determine the tankname for tankID: {}", tankId);
        }
        return result;
    }

    /**
     * Builds the Chart.js JSON config for a single-series line chart with optional
     * min/max threshold lines. Shared by the Report view and the Measurement entry view
     * (PrimeFaces 16 {@code p:chart} consumes this as its JSON string value).
     *
     * @param valuesList      the measurement values (one per label)
     * @param labelsList      the x-axis labels
     * @param seriesLabel     legend label for the measurement series (e.g. unit sign)
     * @param spanGaps        true = connect null values in the line
     * @param chartTitle      chart title (pre-formatted with the tank name)
     * @param unitId          unit for which the threshold lines are resolved (null = no thresholds)
     * @param measurementService backend API for the unit's threshold parameters
     * @param userSession     for language and auth token of the backend call
     */
    protected String buildLineChartJson(List<BigDecimal> valuesList, List<String> labelsList,
                                        String seriesLabel, boolean spanGaps, String chartTitle,
                                        Integer unitId, MeasurementService measurementService,
                                        UserSession userSession) {
        LineChart chart = new LineChart();
        LineData lineData = new LineData();
        LineDataset lineDataset = new LineDataset();

        // Setting Styling and Options
        LineOptions options = buildLineChartOptions(chartTitle);

        lineDataset.setData(valuesList);
        lineDataset.setFill(new Fill<>(false));
        lineDataset.setLabel(seriesLabel);
        lineDataset.setBorderColor(Color.DARK_TURQUOISE);
        lineDataset.setSpanGaps(spanGaps);
        lineDataset.setLineTension(0.1f);

        lineData.addDataset(lineDataset);
        lineData.setLabels(labelsList);

        // Add Threshold Lines if available
        addThresholdLinesToLineDataModel(lineData, valuesList.size(), unitId, measurementService, userSession);

        // Chart konfigurieren
        chart.setData(lineData);
        chart.setOptions(options);

        return chart.toJson();
    }

    /** Common LineChart options: top legend, title plugin, responsive, 1s x-animation. */
    protected LineOptions buildLineChartOptions(String chartTitle) {
        LineOptions options = new LineOptions();

        // Legende
        Legend legend = new Legend();
        legend.setDisplay(true);
        legend.setPosition(Legend.Position.TOP);

        Title title = new Title();
        title.setDisplay(true);
        title.setText(chartTitle);

        options.setPlugins(new Plugins()
                .setTitle(title)
                .setLegend(legend));

        // Linien-Konfiguration
        LineElements lineElements = new LineElements();
        Line line = new Line();
        line.setTension(0.1f);
        line.setBorderWidth(2);
        lineElements.setLine(line);
        options.setElements(lineElements);

        // Responsive Design
        options.setResponsive(true);
        options.setMaintainAspectRatio(true);

        // Animations
        options.setAnimations(new Animations(AnimationType.X, new Animation().setDuration(1000)));

        return options;
    }

    /** Adds dashed green (min) / red (max) threshold lines for the given unit, if the backend reports them. */
    protected void addThresholdLinesToLineDataModel(@NotNull LineData lineData, int dataPointsToThresholded,
                                                    Integer unitId, MeasurementService measurementService,
                                                    UserSession userSession) {
        if (unitId == null || unitId == 0) {
            return;
        }
        ParameterTo parameterTo = null;
        try {
            parameterTo = measurementService.getParameterFor(unitId, userSession.getLanguage(), userSession.getSabiBackendToken());
        } catch (Exception e) {
            log.error("Could not reach backend to access detail parameter infos for unit {}", unitId, e);
            return;
        }
        if (parameterTo == null) {
            return;
        }

        // Minimum Threshold Line
        LineDataset minThresholdDataSet = new LineDataset();
        minThresholdDataSet.setLabel("min.");
        minThresholdDataSet.setBorderColor(Color.GREEN);
        minThresholdDataSet.setLineTension(0f);  // Gerade Linie für Threshold
        minThresholdDataSet.setBorderDash(Arrays.asList(5, 5));  // Gestrichelte Linie
        minThresholdDataSet.setPointRadius(Collections.singletonList(0));  // Keine Punkte anzeigen
        minThresholdDataSet.setFill(new Fill<>(false));
        minThresholdDataSet.setBorderWidth(1);

        // Maximum Threshold Line
        LineDataset maxThresholdDataSet = new LineDataset();
        maxThresholdDataSet.setLabel("max.");
        maxThresholdDataSet.setBorderColor(Color.RED);
        maxThresholdDataSet.setLineTension(0f);  // Gerade Linie für Threshold
        maxThresholdDataSet.setBorderDash(Arrays.asList(5, 5));  // Gestrichelte Linie
        maxThresholdDataSet.setPointRadius(Collections.singletonList(0));  // Keine Punkte anzeigen
        maxThresholdDataSet.setFill(new Fill<>(false));
        maxThresholdDataSet.setBorderWidth(1);

        // Threshold-Werte für jeden Datenpunkt generieren
        List<BigDecimal> min_values = new ArrayList<>();
        List<BigDecimal> max_values = new ArrayList<>();

        for (int i = 0; i < dataPointsToThresholded; i++) {
            min_values.add(BigDecimal.valueOf(parameterTo.getMinThreshold()));
            max_values.add(BigDecimal.valueOf(parameterTo.getMaxThreshold()));
        }

        minThresholdDataSet.setData(min_values);
        maxThresholdDataSet.setData(max_values);

        // Threshold Lines zum Chart hinzufügen
        lineData.addDataset(minThresholdDataSet);
        lineData.addDataset(maxThresholdDataSet);
    }

}
